import { readdirSync, readFileSync } from 'node:fs'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import { expect, test } from 'vitest'

const root = fileURLToPath(new URL('../', import.meta.url))

/** Every Solidity test file under `directory`. */
function testFiles(directory: string): string[] {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const path = join(directory, entry.name)
    if (entry.isDirectory()) return testFiles(path)
    return entry.name.endsWith('.sol') ? [path] : []
  })
}

/** `source` with comments and string contents blanked, keeping every offset and line. */
function code(source: string) {
  return source.replace(/\/\/[^\n]*|\/\*[\s\S]*?\*\/|"(?:[^"\\\n]|\\.)*"/g, (match) =>
    match.startsWith('"') ? '""'.padEnd(match.length, ' ') : match.replace(/[^\n]/g, ' '),
  )
}

/** The offset of the semicolon ending the statement that starts at `from`. */
function statementEnd(text: string, from: number) {
  let depth = 0
  for (let i = from; i < text.length; i++) {
    const char = text[i]!
    if ('([{'.includes(char)) depth++
    else if (')]}'.includes(char)) depth--
    else if (char === ';' && depth === 0) return i
  }
  return text.length
}

/** Whether the block closed by the brace at `close` is a function body. */
function closesFunction(text: string, close: number) {
  let depth = 0
  for (let i = close; i >= 0; i--) {
    if (text[i] === '}') depth++
    else if (text[i] === '{' && --depth === 0) {
      const header = text.slice(0, i).split(/[;{}]/).pop()!
      return /^\s*function\b/.test(header)
    }
  }
  return false
}

// Forge deploys a project contract a test constructs through `vm.deployCode`. When that construction is the
// call an expected revert covers, its revert ends the whole test function, so later statements never run.
test('a construction expected to revert ends its test function', () => {
  const problems: string[] = []
  for (const file of testFiles(join(root, 'test'))) {
    const text = code(readFileSync(file, 'utf8'))
    for (const match of text.matchAll(/\bvm\.expect(?:Partial)?Revert\s*\(/g)) {
      const next = statementEnd(text, match.index) + 1
      const end = statementEnd(text, next)
      if (!/\bnew\s+[A-Z]\w*\s*[({]/.test(text.slice(next, end))) continue
      const after = text.slice(end + 1).search(/\S/) + end + 1
      if (text[after] === '}' && closesFunction(text, after)) continue
      const line = text.slice(0, match.index).split('\n').length
      problems.push(`${relative(root, file)}:${line}`)
    }
  }
  expect(problems, 'deploy through an external call, such as this.deployX(...)').toEqual([])
})
