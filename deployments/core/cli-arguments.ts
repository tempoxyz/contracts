import { parseArgs } from 'node:util'
import { capabilityModules } from '../modules/index.js'

const commands = ['plan', 'deploy', 'status', 'verify', 'deposit'] as const
export type Command = (typeof commands)[number]
type Form = Command | 'deposit --broadcast'

const skipLiveFlags = capabilityModules.flatMap((module) =>
  module.liveCheck ? [module.liveCheck.flag] : [],
)
type Option = ({ type: 'boolean' } | { type: 'string'; metavar: string }) & {
  only?: readonly Form[]
  required?: true
  ignoredBy?: Command
}
const toggle = { type: 'boolean', default: false } as const
const deposit = { only: ['deposit'] } as const
const options = {
  assets: { type: 'string', metavar: 'amount', required: true, ...deposit },
  broadcast: { ...toggle, only: ['deposit --broadcast'], required: true },
  account: { type: 'string', metavar: 'address', ...deposit },
  receiver: { type: 'string', metavar: 'address', ...deposit },
  'slippage-bps': { type: 'string', metavar: 'bps', ...deposit },
  watch: { ...toggle, only: ['deploy'] },
  'resubmit-verification': { ...toggle, only: ['deploy', 'verify'] },
  ...Object.fromEntries(
    skipLiveFlags.map((flag) => [
      `skip-${flag}`,
      { ...toggle, only: ['verify', 'deposit --broadcast'] } as const,
    ]),
  ),
  'trusted-identity': { type: 'string', metavar: 'path' },
  'rpc-url': { type: 'string', metavar: 'url', ignoredBy: 'status' },
  json: toggle,
} as const
const entries: [string, Option][] = Object.entries(options)

export function isCommand(value: string | undefined): value is Command {
  return commands.some((command) => command === value)
}

function allowed(option: Option, command: Command, broadcast: boolean) {
  return (
    !option.only ||
    option.only.includes(command) ||
    (command === 'deposit' && broadcast && option.only.includes('deposit --broadcast'))
  )
}

export function lifecycleUsage(only?: Command) {
  return (only ? [only] : commands).flatMap((command) =>
    (command === 'deposit' ? [false, true] : [false]).map((broadcast) => {
      const flags = entries
        .filter(([, spec]) => allowed(spec, command, broadcast) && spec.ignoredBy !== command)
        .map(([flag, spec]) => {
          const text = `--${flag}${spec.type === 'string' ? ` <${spec.metavar}>` : ''}`
          return spec.required ? text : `[${text}]`
        })
      return [`pnpm earn ${command} <profile.json>`, ...flags].join(' ')
    }),
  )
}

export function parseArguments(command: Command, args: string[]) {
  const { values } = parseArgs({ args, options })
  const { 'rpc-url': rpcUrl, watch, json, account, assets, broadcast, receiver } = values
  const allValues: Record<string, unknown> = values
  for (const [flag, spec] of entries) {
    const value = allValues[flag]
    if (value === '') throw new Error(`--${flag} requires a value`)
    if (value && !allowed(spec, command, broadcast))
      throw new Error(`--${flag} is supported only by ${spec.only!.join(' or ')}`)
  }
  for (const [flag, spec] of entries) {
    if (spec.required && allowed(spec, command, broadcast) && allValues[flag] === undefined)
      throw new Error(`--${flag} is required by ${command}`)
  }
  const slippage = values['slippage-bps']
  const slippageBps = slippage === undefined ? undefined : Number(slippage)
  if (
    slippageBps !== undefined &&
    (!Number.isInteger(slippageBps) || slippageBps < 0 || slippageBps >= 10_000)
  )
    throw new Error('--slippage-bps must be an integer from 0 through 9999')
  return {
    account,
    assets,
    broadcast,
    receiver,
    resubmit: values['resubmit-verification'],
    rpcUrl,
    skipLive: skipLiveFlags.filter((flag) => allValues[`skip-${flag}`]),
    slippageBps,
    watch,
    json,
    trustedIdentity: values['trusted-identity'],
  }
}
