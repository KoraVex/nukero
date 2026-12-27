const assert = require('node:assert/strict')
const vm = require('node:vm')
const rows = []
let locked = false, mail = 0, charges = 0, available = true
const sheet = {
  appendRow(row) { assert(locked); rows.push([...row]) },
  setFrozenRows() {},
  getLastRow() { return rows.length },
  getRange(start, col) {
    assert(locked)
    return {
      getValue: () => rows[start - 1][col - 1],
      setValue: value => { rows[start - 1][col - 1] = value },
      createTextFinder: value => ({
        matchEntireCell() { return this },
        findNext: () => rows.slice(start - 1).find(row => row[col - 1] === value)
      })
    }
  }
}
const ctx = {
  ContentService: { MimeType: {}, createTextOutput: s => ({ setMimeType: () => JSON.parse(s) }) },
  LockService: { getScriptLock: () => ({
    waitLock() { assert(!locked); locked = true },
    releaseLock() { assert(locked); locked = false }
  }) },
  SpreadsheetApp: { flush() { assert(locked) }, getActiveSpreadsheet() {
    if (!available) throw Error()
    return { getSheetByName: () => rows.length ? sheet : null, insertSheet: () => sheet }
  } },
  PropertiesService: { getScriptProperties: () => ({
    getProperty: k => k === 'NOTIFY_EMAIL' ? 'test@example.com' : null, setProperty() {}
  }) },
  Utilities: { formatDate: () => 'day' },
  CacheService: { getScriptCache: () => ({ get: () => charges, put: () => charges++ }) },
  MailApp: { getRemainingDailyQuota: () => 1, sendEmail() { assert(!locked); mail++; throw Error() } }
}
vm.runInNewContext(require('node:fs').readFileSync(__dirname + '/Code.gs','utf8'), ctx)
function send(eventId, rating = 1) {
  const contents = JSON.stringify({ schema: 1, kind: 'feedback', installId: '1'.repeat(36),
    appVersion: '1', eventId, rating })
  return ctx.doPost({ postData: { contents } }).status
}
const id = 'a'.repeat(32)
assert.equal(send(id), 200)
ctx.PER_INSTALL_PER_HOUR = 1
assert.equal(send(id), 200)
assert.equal(send(id), 200)
assert.deepEqual([charges, mail, rows.length], [1, 1, 2])
ctx.PER_INSTALL_PER_HOUR = 10
assert.equal(send('bad'), 400)
assert.equal(send(undefined, 5), 200)
available = false
assert.notEqual(send('b'.repeat(32)), 200)
assert.deepEqual([charges, mail, rows.length, locked], [2, 2, 3, false])

// Arrays stringify to valid keys and IDs, but are not valid field types.
available = true
const valid = { schema: 1, kind: 'feedback', installId: '1'.repeat(36), appVersion: '1', rating: 5 }
for (const key of ['kind', 'installId']) {
  const contents = JSON.stringify({ ...valid, [key]: [valid[key]] })
  assert.equal(ctx.doPost({ postData: { contents } }).status, 400)
}
assert.deepEqual([charges, mail, rows.length, locked], [2, 2, 3, false])
