import { readdirSync, readFileSync } from 'node:fs'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import { describe, expect, test } from 'vitest'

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

/** Whether the block closed by the brace at `close` is the body of a public or external test entry point. */
function closesTestEntryPoint(text: string, close: number) {
  let depth = 0
  for (let i = close; i >= 0; i--) {
    if (text[i] === '}') depth++
    else if (text[i] === '{' && --depth === 0) {
      const header = text.slice(0, i).split(/[;{}]/).pop()!
      return /^\s*function\s+(?:test|invariant)\w*\s*\([^)]*\)[^]*\b(?:public|external)\b/.test(
        header,
      )
    }
  }
  return false
}

/**
 * The lines of `source` where an expected revert covers a construction that more statements follow.
 * Forge deploys a project contract a test constructs through `vm.deployCode`; when an expected revert
 * covers that construction, its revert ends the whole test function, so later statements never run.
 */
function refusedConstructions(source: string) {
  const text = code(source)
  const lines: number[] = []
  for (const match of text.matchAll(/\bvm\.expect(?:Partial)?Revert\s*\(/g)) {
    // Cheatcode calls never consume an expected revert, so the covered call is the first other statement.
    let next = statementEnd(text, match.index) + 1
    let end = statementEnd(text, next)
    while (end < text.length && /^\s*vm\.\w+\s*\(/.test(text.slice(next, end))) {
      next = end + 1
      end = statementEnd(text, next)
    }
    if (!/\bnew\s+[A-Z]\w*\s*[({]/.test(text.slice(next, end))) continue
    // Only a test's own last statement ends nothing else: an internal helper runs in its caller's frame.
    const after = text.slice(end + 1).search(/\S/) + end + 1
    if (text[after] === '}' && closesTestEntryPoint(text, after)) continue
    lines.push(text.slice(0, match.index).split('\n').length)
  }
  return lines
}

describe('refusedConstructions', () => {
  const lines = (body: string) => refusedConstructions(`contract T {\n${body}\n}`)

  test('flags a construction that more statements follow', () => {
    expect(
      lines(`function testA() public {
        vm.expectRevert(E.selector);
        new C(0);
        assertTrue(ok);
      }`),
    ).toEqual([3])
  })

  test('accepts a construction that ends its test', () => {
    expect(
      lines(`function testA() public {
        vm.expectRevert(E.selector);
        new C(0);
      }
      function invariantA() external {
        vm.expectRevert(E.selector);
        new C(0);
      }`),
    ).toEqual([])
  })

  test('accepts a construction through an external call', () => {
    expect(
      lines(`function testA() public {
        vm.expectRevert(E.selector);
        this.deployC(0);
        assertTrue(ok);
      }`),
    ).toEqual([])
  })

  test('looks past cheatcodes to the covered statement', () => {
    expect(
      lines(`function testA() public {
        vm.expectRevert(E.selector);
        vm.prank(owner);
        new C(0);
        assertTrue(ok);
      }
      function testB() public {
        vm.expectRevert(E.selector);
        vm.prank(owner);
        new C(0);
      }`),
    ).toEqual([3])
  })

  test('flags a construction that ends an internal helper or a loop body', () => {
    expect(
      lines(`function _rejectZero() internal {
        vm.expectRevert(E.selector);
        new C(0);
      }
      function testA() public {
        for (uint256 i; i < 2; i++) {
          vm.expectRevert(E.selector);
          new C(i);
        }
      }`),
    ).toEqual([3, 8])
  })
})

test('no test runs more statements after a construction expected to revert', () => {
  const problems = testFiles(join(root, 'test')).flatMap((file) =>
    refusedConstructions(readFileSync(file, 'utf8')).map(
      (line) => `${relative(root, file)}:${line}`,
    ),
  )
  expect(problems, 'deploy through an external call, such as this.deployX(...)').toEqual([])
})
