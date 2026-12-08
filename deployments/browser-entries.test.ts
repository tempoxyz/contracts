import { isBuiltin } from 'node:module'
import { fileURLToPath } from 'node:url'
import { build } from 'vp'
import { test } from 'vitest'
import manifest from './package.json' with { type: 'json' }

test('the browser deployment entry bundles without first-party Node imports', async () => {
  await build({
    configFile: false,
    logLevel: 'silent',
    plugins: [
      {
        name: 'reject-node-builtins',
        enforce: 'pre',
        resolveId(id, importer) {
          if (isBuiltin(id) && !importer?.includes('/node_modules/'))
            this.error(`${importer} imports ${id} from a browser entry`)
        },
      },
    ],
    build: {
      write: false,
      minify: false,
      lib: {
        entry: fileURLToPath(new URL(manifest.exports['./deployments'], import.meta.url)),
        formats: ['es'],
      },
    },
  })
}, 30_000)
