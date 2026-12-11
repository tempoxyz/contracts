import {
  createPublicClient,
  http,
  numberToHex,
  ResourceNotFoundRpcError,
  type Hex,
  type HttpTransportConfig,
  type PublicClient,
  type Transport,
} from 'viem'
import { Transport as TempoTransport } from 'viem/tempo'

/**
 * HTTP transport for lifecycle RPC clients. Hosted public RPCs enforce short burst limits, and
 * reconciliation issues many parallel reads, so retry with exponential backoff (about 16s in total)
 * instead of viem's default three quick retries.
 */
export function rpcTransport(url: string | undefined, config: HttpTransportConfig = {}) {
  const rpc = rpcConfiguration('TEMPO', {}, url)
  const headers = new Headers(config.fetchOptions?.headers)
  if (rpc.headers && !headers.has('Authorization'))
    headers.set('Authorization', rpc.headers.Authorization)
  return http(
    rpc.url,
    retryUnimportedBlocks({
      retryCount: 6,
      retryDelay: 250,
      ...config,
      // viem merges headers by object spread, so a Headers instance would silently lose every entry.
      fetchOptions: { ...config.fetchOptions, headers: Object.fromEntries(headers) },
    }),
  )
}

/**
 * HTTP transport for Zone RPCs. Tempo API endpoints authenticate with `tempo-api-key` and take no
 * Zone authorization, so they use a plain HTTP transport.
 */
export function zoneTransport(url: string, config: TempoTransport.HttpConfig = {}) {
  if (!new Headers(config.fetchOptions?.headers).get('tempo-api-key')?.trim())
    return TempoTransport.http(url, retryUnimportedBlocks(config))
  const { store: _store, ...httpConfig } = config
  return http(url, retryUnimportedBlocks(httpConfig))
}

/**
 * Reports `-32001` as a 503 so viem's retry loop handles it: a load-balanced node may not have
 * imported a block another node reported yet. Only the first chunk is parsed, so viem's body size
 * limit still bounds larger responses.
 */
function retryUnimportedBlocks<config extends HttpTransportConfig>(config: config): config {
  const fetchFn = config.fetchFn ?? fetch
  return {
    ...config,
    fetchFn: async (input, init) => {
      const response = await fetchFn(input, init)
      const reader = response.ok ? response.clone().body?.getReader() : undefined
      if (!reader) return response
      const { value } = await reader.read()
      // A tee'd branch's cancel settles only once the other branch is consumed too.
      void reader.cancel()
      if (!value) return response
      const text = new TextDecoder().decode(value)
      try {
        if (JSON.parse(text).error?.code !== ResourceNotFoundRpcError.code) return response
      } catch {
        return response
      }
      void response.body?.cancel()
      // No headers: the 200's Retry-After would otherwise override viem's backoff.
      return new Response(text, { status: 503 })
    },
  }
}

const clients = new Map<string, PublicClient>()
const readFloors = new Map<string, bigint>()

/**
 * Makes `url`'s shared client read `latest` no earlier than `blockNumber`, such as a receipt
 * block this process already observed, so a load-balanced node behind it cannot serve older state.
 */
export function raiseReadFloor(url: string, blockNumber: bigint) {
  const floor = readFloors.get(url)
  if (floor === undefined || blockNumber > floor) readFloors.set(url, blockNumber)
}

/**
 * The lifecycle client for `url`. With `blockNumber`, it reads the chain as of that block;
 * otherwise `latest` is the head, but never before the floor {@link raiseReadFloor} set. See
 * {@link atBlock}.
 */
export function rpcClient(url: string, blockNumber?: bigint): PublicClient {
  if (blockNumber !== undefined) {
    const block = numberToHex(blockNumber)
    return createPublicClient({ transport: atBlock(rpcTransport(url), async () => block) })
  }
  let client = clients.get(url)
  if (!client) {
    const transport = atBlock(rpcTransport(url), async (request) => {
      const floor = readFloors.get(url)
      if (floor === undefined) return undefined
      const head = BigInt((await request({ method: 'eth_blockNumber' })) as Hex)
      return numberToHex(head > floor ? head : floor)
    })
    clients.set(url, (client = createPublicClient({ transport })))
  }
  return client
}

/** Position of the block parameter in state reads that default to `latest`. */
const blockParameter: Readonly<Record<string, number>> = {
  eth_call: 1,
  eth_getBalance: 1,
  eth_getBlockByNumber: 0,
  eth_getCode: 1,
  eth_getProof: 2,
  eth_getStorageAt: 2,
  eth_getTransactionCount: 1,
}

/**
 * Serves the head and `latest` state reads as of the block `resolve` names, such as the block of
 * a receipt a check must observe; `undefined` leaves the request as it is. A load-balanced node
 * that has not imported the block answers `-32001`, which {@link rpcTransport} retries, or a null
 * block, retried here, instead of older state with no error. If the block stays missing, `resolve`
 * is asked again, since a head one node reported may be ahead of the node serving the read; a
 * read never moves below what `resolve` names, so it fails rather than return older state.
 */
function atBlock(
  transport: Transport,
  resolve: (request: ReturnType<Transport>['request']) => Promise<Hex | undefined>,
): Transport {
  return (parameters) => {
    const resolved = transport(parameters)
    const request = (async (args, options) => {
      const index = blockParameter[args.method]
      if (args.method !== 'eth_blockNumber' && index === undefined)
        return resolved.request(args, options)
      const params = [...((args.params as unknown[] | undefined) ?? [])]
      if (index !== undefined && params[index] !== undefined && params[index] !== 'latest')
        return resolved.request(args, options)
      let block = await resolve(resolved.request)
      if (block === undefined) return resolved.request(args, options)
      if (index === undefined) return block
      const at = async (block: Hex) => {
        const pinned = [...params]
        pinned[index] = block
        for (let attempt = 0; ; attempt++) {
          const result = await resolved.request({ ...args, params: pinned }, options)
          if (result !== null || args.method !== 'eth_getBlockByNumber' || attempt === 6)
            return result
          await new Promise((done) => setTimeout(done, 250 * 2 ** attempt))
        }
      }
      for (let resample = 0; ; resample++) {
        let missing: unknown
        try {
          const result = await at(block)
          if (result !== null) return result
          missing = result
        } catch (error) {
          // Other errors, such as an execution revert, describe the block that was read.
          if (!isMissingBlock(error)) throw error
          missing = error
        }
        const next = resample < 3 ? await resolve(resolved.request) : undefined
        if (next === undefined || next === block) {
          if (missing === null) return null
          throw missing
        }
        block = next
      }
    }) as typeof resolved.request
    return { ...resolved, request }
  }
}

/**
 * Whether `error` says the node lacks the requested block: `-32001`, which
 * {@link retryUnimportedBlocks} reports as a 503, or a missing header or block message.
 */
function isMissingBlock(error: unknown): boolean {
  for (let cause = error; cause instanceof Object; cause = (cause as { cause?: unknown }).cause) {
    const { code, status, message } = cause as {
      code?: unknown
      status?: unknown
      message?: unknown
    }
    if (code === ResourceNotFoundRpcError.code || status === 503) return true
    if (
      typeof message === 'string' &&
      /header not found|block not found|unknown block/i.test(message)
    )
      return true
  }
  return false
}

/** The lifecycle transport of a configured RPC: its credential headers and a 60s request timeout. */
export function configuredRpcTransport(rpc: {
  url: string | undefined
  headers?: Record<string, string> | undefined
}) {
  return rpcTransport(rpc.url, {
    ...(rpc.headers ? { fetchOptions: { headers: rpc.headers } } : {}),
    timeout: 60_000,
  })
}

/**
 * The trimmed 32-byte, 0x-prefixed private key in environment variable `name`; unset or blank is
 * `undefined` unless `required`.
 */
export function envPrivateKey(
  environment: Readonly<Record<string, string | undefined>>,
  name: string,
  options: { required: true },
): Hex
export function envPrivateKey(
  environment: Readonly<Record<string, string | undefined>>,
  name: string,
  options?: { required?: boolean },
): Hex | undefined
export function envPrivateKey(
  environment: Readonly<Record<string, string | undefined>>,
  name: string,
  options: { required?: boolean } = {},
) {
  const value = environment[name]?.trim()
  if (!value) {
    if (options.required) throw new Error(`${name} is required`)
    return undefined
  }
  if (!/^0x[0-9a-fA-F]{64}$/.test(value)) {
    throw new Error(`${name} must be a 32-byte 0x-prefixed private key`)
  }
  return value as Hex
}

/** Returns a credential-free URL, an executable URL, and optional request headers. */
export function rpcConfiguration(
  prefix: 'TEMPO' | 'ZONE',
  values: Readonly<Record<string, string | undefined>>,
  fallbackUrl?: string,
) {
  const rawUrl = values[`${prefix}_RPC_URL`] || fallbackUrl
  const { parsed, username, password } = (() => {
    try {
      const parsed = rawUrl ? new URL(rawUrl) : undefined
      if (parsed && !['http:', 'https:'].includes(parsed.protocol)) throw new Error()
      return {
        parsed,
        username: values[`${prefix}_RPC_USERNAME`] || decodeURIComponent(parsed?.username ?? ''),
        password: values[`${prefix}_RPC_PASSWORD`] || decodeURIComponent(parsed?.password ?? ''),
      }
    } catch {
      // URL errors retain raw input as an enumerable property, including malformed userinfo.
      throw new Error(
        `${prefix}_RPC_URL must be a valid HTTP(S) URL with valid credential encoding`,
      )
    }
  })()
  if (parsed) {
    parsed.username = ''
    parsed.password = ''
  }
  if (Boolean(username) !== Boolean(password)) {
    throw new Error(`${prefix}_RPC_USERNAME and ${prefix}_RPC_PASSWORD must be configured together`)
  }
  const headers = username
    ? { Authorization: `Basic ${Buffer.from(`${username}:${password}`).toString('base64')}` }
    : undefined
  const authenticatedUrl = parsed ? new URL(parsed) : undefined
  if (authenticatedUrl && username) {
    authenticatedUrl.username = encodeURIComponent(username)
    authenticatedUrl.password = encodeURIComponent(password)
  }
  return {
    authenticatedUrl: authenticatedUrl?.toString(),
    headers,
    url: parsed?.toString(),
  }
}

/** Renders only a sanitized message, never an error object's enumerable RPC request or cause. */
export function sanitizedDiagnostic(error: unknown): string {
  const message = error instanceof Error ? error.message : 'Operation failed with an unknown error'
  return message
    .replace(/(https?:\/\/)[^\s/]*@/gi, '$1[redacted]@')
    .replace(/(Authorization[\s"':=]+)(?:Basic|Bearer)\s+[^\s,}]+/gi, '$1[redacted]')
}
