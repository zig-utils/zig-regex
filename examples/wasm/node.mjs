// zig build wasm && node examples/wasm/node.mjs

import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { load } from './regex.mjs'

const Regex = await load(readFile(new URL('../../zig-out/lib/zig_regex.wasm', import.meta.url)))
console.log(`zig-regex ${Regex.version}`)

const pair = new Regex('(\\w+)=(\\d+)?', 'i')
const matches = pair.matchAll('é: A=1, b=, C=33')
console.log(matches)
assert.deepEqual(matches.map(match => match.text), ['A=1', 'b=', 'C=33'])
assert.deepEqual(matches[1], { text: 'b=', start: 9, end: 11, groups: ['b', undefined] })
assert.equal(pair.test('none'), false)
pair.free()

// Empty matches advance by whole characters.
const empty = new Regex('x*')
assert.deepEqual(empty.matchAll('éx').map(match => match.start), [0, 2, 3])
empty.free()

// A lookahead and a backreference run on the backtracking engine.
const word = new Regex('\\b(\\w)(?=\\w*\\1\\b)\\w+', '', { ecmascript: true })
assert.deepEqual(word.matchAll('level up stats').map(match => match.text), ['level', 'stats'])
word.free()

assert.throws(() => new Regex('(a'), /invalid pattern/)
