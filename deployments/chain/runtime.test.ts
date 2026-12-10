import { createServer, type IncomingHttpHeaders } from 'node:http'
import { createPublicClient, type HttpTransportConfig } from 'viem'
import { describe, expect, test } from 'vitest'

import {
  configuredRpcTransport,
  raiseReadFloor,
  rpcClient,
  rpcConfiguration,
  rpcTransport,
  sanitizedDiagnostic,
} from './runtime.js'

describe('deployment runtime', () => {
  test('separates display and authenticated RPC URLs', () => {
    expect(
      rpcConfiguration('TEMPO', {
        TEMPO_RPC_URL: 'https://user:password@rpc.example/path',
      }),
    ).toMatchObject({
      url: 'https://rpc.example/path',
      authenticatedUrl: 'https://user:password@rpc.example/path',
      headers: { Authorization: 'Basic dXNlcjpwYXNzd29yZA==' },
    })
  })
})

describe('RPC credential boundaries', () => {
  test.each(['%41', 'a:b@c/?#', 'ü%2F+ space'])(
    'preserves literal password %s in both representations',
    (password) => {
      const rpc = rpcConfiguration('TEMPO', {
        TEMPO_RPC_URL: 'https://rpc.example',
        TEMPO_RPC_USERNAME: 'user%41',
        TEMPO_RPC_PASSWORD: password,
      })
      const url = new URL(rpc.authenticatedUrl!)
      expect(decodeURIComponent(url.username)).toBe('user%41')
      expect(decodeURIComponent(url.password)).toBe(password)
      expect(rpc.headers?.Authorization).toBe(
        `Basic ${Buffer.from(`user%41:${password}`).toString('base64')}`,
      )
    },
  )

  test('malformed URL errors never retain raw credential input', () => {
    try {
      rpcConfiguration('TEMPO', { TEMPO_RPC_URL: 'https://user:secret@[bad' })
      throw new Error('expected validation failure')
    } catch (error) {
      expect(String(error)).toContain('must be a valid HTTP(S) URL')
      expect(String(error)).not.toContain('secret')
      expect(JSON.stringify(error)).not.toContain('secret')
    }
  })

  test('transport exposes only credential-free URL metadata and sends auth as a header', () => {
    const configured = rpcTransport('https://user:secret@rpc.example')({ chain: undefined })
    expect(configured.value?.url).toBe('https://rpc.example/')
    expect(new Headers(configured.value?.fetchOptions?.headers).get('Authorization')).toBe(
      'Basic dXNlcjpzZWNyZXQ=',
    )
  })

  test('diagnostics render a sanitized message without inspecting nested properties', () => {
    const error = new TypeError('RPC https://user:secret@rpc.example failed')
    Object.assign(error, { input: 'super-secret', cause: { url: 'secret-cause' } })
    expect(sanitizedDiagnostic(error)).toBe('RPC https://[redacted]@rpc.example failed')
    expect(sanitizedDiagnostic(new Error('Authorization: Basic dXNlcjpzZWNyZXQ='))).not.toContain(
      'dXNlcjpzZWNyZXQ=',
    )
  })
})

describe('RPC headers on the wire', () => {
  test.each(['record', 'tuples', 'headers', 'configured'] as const)(
    'sends URL-derived Basic auth and caller headers through %s configuration',
    async (kind) => {
      let received: IncomingHttpHeaders | undefined
      const server = createServer((request, response) => {
        received = request.headers
        response.setHeader('content-type', 'application/json')
        response.end(JSON.stringify({ jsonrpc: '2.0', id: 1, result: '0x1079' }))
      })
      await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
      try {
        const address = server.address()
        if (!address || typeof address === 'string') throw new Error('Missing local RPC address')
        const url = `http://user:password@127.0.0.1:${address.port}`
        const entries: [string, string][] = [['X-Request-Tag', 'caller-header']]
        const headers: NonNullable<HttpTransportConfig['fetchOptions']>['headers'] =
          kind === 'headers'
            ? new Headers(entries)
            : kind === 'tuples'
              ? entries
              : Object.fromEntries(entries)
        const client = createPublicClient({
          transport:
            kind === 'configured'
              ? configuredRpcTransport({ url, headers: Object.fromEntries(entries) })
              : rpcTransport(url, { fetchOptions: { headers }, retryCount: 0 }),
        })
        await expect(client.getChainId()).resolves.toBe(4217)
        expect(received?.authorization).toBe('Basic dXNlcjpwYXNzd29yZA==')
        expect(received?.['x-request-tag']).toBe('caller-header')
        expect(received?.['content-type']).toBe('application/json')
      } finally {
        server.closeAllConnections()
        await new Promise<void>((resolve, reject) =>
          server.close((error) => (error ? reject(error) : resolve())),
        )
      }
    },
  )

  test('explicit mixed-case authorization overrides URL credentials on the wire', async () => {
    let authorization: string | undefined
    const server = createServer((request, response) => {
      authorization = request.headers.authorization
      response.setHeader('content-type', 'application/json')
      response.end(JSON.stringify({ jsonrpc: '2.0', id: 1, result: '0x1079' }))
    })
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
    try {
      const address = server.address()
      if (!address || typeof address === 'string') throw new Error('Missing local RPC address')
      const client = createPublicClient({
        transport: rpcTransport(`http://user:password@127.0.0.1:${address.port}`, {
          fetchOptions: { headers: { aUtHoRiZaTiOn: 'Bearer caller-token' } },
          retryCount: 0,
        }),
      })
      await expect(client.getChainId()).resolves.toBe(4217)
      expect(authorization).toBe('Bearer caller-token')
    } finally {
      server.closeAllConnections()
      await new Promise<void>((resolve, reject) =>
        server.close((error) => (error ? reject(error) : resolve())),
      )
    }
  })
})

describe('reads pinned to a block', () => {
  test('serve the head and latest reads at the block, retrying nodes that have not imported it', async () => {
    const requests: { method: string; params: unknown[] }[] = []
    let callsBehind = 2
    let blocksBehind = 1
    const server = createServer((request, response) => {
      let body = ''
      request.on('data', (chunk) => (body += chunk))
      request.on('end', () => {
        const { id, method, params } = JSON.parse(body)
        requests.push({ method, params })
        response.setHeader('content-type', 'application/json')
        // A load-balanced node one block behind: it rejects the call and has no such block yet.
        if (method === 'eth_call' && params[1] === '0x2a' && callsBehind-- > 0)
          return response.end(
            JSON.stringify({
              jsonrpc: '2.0',
              id,
              error: { code: -32001, message: 'header not found' },
            }),
          )
        if (method === 'eth_getBlockByNumber' && blocksBehind-- > 0)
          return response.end(JSON.stringify({ jsonrpc: '2.0', id, result: null }))
        if (method === 'eth_getBlockByNumber')
          return response.end(
            JSON.stringify({
              jsonrpc: '2.0',
              id,
              result: { number: params[0], hash: `0x${'11'.repeat(32)}`, timestamp: '0x1' },
            }),
          )
        response.end(JSON.stringify({ jsonrpc: '2.0', id, result: '0x01' }))
      })
    })
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
    try {
      const address = server.address()
      if (!address || typeof address === 'string') throw new Error('Missing local RPC address')
      const client = rpcClient(`http://127.0.0.1:${address.port}`, 42n)
      const to = '0x00000000000000000000000000000000000000aa'
      await expect(client.getBlockNumber({ cacheTime: 0 })).resolves.toBe(42n)
      await expect(client.call({ to, data: '0x' })).resolves.toEqual({ data: '0x01' })
      await expect(client.getBlock()).resolves.toMatchObject({ number: 42n })
      await client.getCode({ address: to, blockNumber: 7n })
      expect(requests.map(({ method }) => method)).toEqual([
        'eth_call',
        'eth_call',
        'eth_call',
        'eth_getBlockByNumber',
        'eth_getBlockByNumber',
        'eth_getCode',
      ])
      expect(requests[2]?.params[1]).toBe('0x2a')
      expect(requests[4]?.params[0]).toBe('0x2a')
      // An explicit block is left as the caller asked.
      expect(requests[5]?.params[1]).toBe('0x7')
    } finally {
      server.closeAllConnections()
      await new Promise<void>((resolve, reject) =>
        server.close((error) => (error ? reject(error) : resolve())),
      )
    }
  })
  test.each([
    ['resample the head', ['0x2c', '0x2b'], '0x2b'],
    ['fail instead of reading the floor', ['0x2c'], undefined],
  ])(
    '%s when the node serving a read lacks the sampled head',
    async (_label, heads, read) => {
      const calls: unknown[] = []
      let samples = 0
      const server = createServer((request, response) => {
        let body = ''
        request.on('data', (chunk) => (body += chunk))
        request.on('end', () => {
          const { id, method, params } = JSON.parse(body)
          response.setHeader('content-type', 'application/json')
          if (method === 'eth_blockNumber') {
            const result = heads[Math.min(samples++, heads.length - 1)]
            return response.end(JSON.stringify({ jsonrpc: '2.0', id, result }))
          }
          calls.push(params[1])
          // Another node reported head 44; this one has blocks up to 43, above the floor 42.
          if (params[1] === '0x2c')
            return response.end(
              JSON.stringify({
                jsonrpc: '2.0',
                id,
                error: { code: -32001, message: 'header not found' },
              }),
            )
          response.end(JSON.stringify({ jsonrpc: '2.0', id, result: '0x01' }))
        })
      })
      await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
      try {
        const address = server.address()
        if (!address || typeof address === 'string') throw new Error('Missing local RPC address')
        const url = `http://127.0.0.1:${address.port}`
        raiseReadFloor(url, 42n)
        const to = '0x00000000000000000000000000000000000000aa'
        if (read) {
          await expect(rpcClient(url).call({ to, data: '0x' })).resolves.toEqual({ data: '0x01' })
          expect(calls.at(-1)).toBe(read)
        } else await expect(rpcClient(url).call({ to, data: '0x' })).rejects.toThrow()
        expect(calls).not.toContain('0x2a')
      } finally {
        server.closeAllConnections()
        await new Promise<void>((resolve, reject) =>
          server.close((error) => (error ? reject(error) : resolve())),
        )
      }
    },
    60_000,
  )

  test('report a revert at the sampled head instead of reading the floor', async () => {
    const calls: unknown[] = []
    const server = createServer((request, response) => {
      let body = ''
      request.on('data', (chunk) => (body += chunk))
      request.on('end', () => {
        const { id, method, params } = JSON.parse(body)
        response.setHeader('content-type', 'application/json')
        if (method === 'eth_blockNumber')
          return response.end(JSON.stringify({ jsonrpc: '2.0', id, result: '0x2b' }))
        calls.push(params[1])
        if (params[1] === '0x2b')
          return response.end(
            JSON.stringify({
              jsonrpc: '2.0',
              id,
              error: { code: 3, message: 'execution reverted' },
            }),
          )
        response.end(JSON.stringify({ jsonrpc: '2.0', id, result: '0x01' }))
      })
    })
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
    try {
      const address = server.address()
      if (!address || typeof address === 'string') throw new Error('Missing local RPC address')
      const url = `http://127.0.0.1:${address.port}`
      raiseReadFloor(url, 42n)
      const to = '0x00000000000000000000000000000000000000aa'
      await expect(rpcClient(url).call({ to, data: '0x' })).rejects.toThrow(/revert/i)
      expect(calls).not.toContain('0x2a')
    } finally {
      server.closeAllConnections()
      await new Promise<void>((resolve, reject) =>
        server.close((error) => (error ? reject(error) : resolve())),
      )
    }
  })

  test('never read latest before a raised floor', async () => {
    const requests: { method: string; params: unknown[] }[] = []
    let head = '0x10'
    const server = createServer((request, response) => {
      let body = ''
      request.on('data', (chunk) => (body += chunk))
      request.on('end', () => {
        const { id, method, params } = JSON.parse(body)
        requests.push({ method, params })
        response.setHeader('content-type', 'application/json')
        response.end(
          JSON.stringify({
            jsonrpc: '2.0',
            id,
            result: method === 'eth_blockNumber' ? head : '0x01',
          }),
        )
      })
    })
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
    try {
      const address = server.address()
      if (!address || typeof address === 'string') throw new Error('Missing local RPC address')
      const url = `http://127.0.0.1:${address.port}`
      const client = rpcClient(url)
      const to = '0x00000000000000000000000000000000000000aa'
      // No floor yet: latest is left to the node.
      await client.call({ to, data: '0x' })
      raiseReadFloor(url, 42n)
      raiseReadFloor(url, 7n)
      // A node behind the floor: reads go to the floor block instead of its older head.
      await client.call({ to, data: '0x' })
      await expect(client.getBlockNumber({ cacheTime: 0 })).resolves.toBe(42n)
      // Once the head passes the floor, reads follow the head.
      head = '0x40'
      await client.call({ to, data: '0x' })
      const calls = requests.filter(({ method }) => method === 'eth_call')
      expect(calls.map(({ params }) => params[1])).toEqual(['latest', '0x2a', '0x40'])
    } finally {
      server.closeAllConnections()
      await new Promise<void>((resolve, reject) =>
        server.close((error) => (error ? reject(error) : resolve())),
      )
    }
  })
})
