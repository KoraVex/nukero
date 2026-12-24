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

// Usage statistics: validated, never mailed, separate daily budget.
available = true
rows.length = 0
const budgets = []
ctx.PropertiesService = { getScriptProperties: () => ({
  getProperty: k => k === 'NOTIFY_EMAIL' ? 'test@example.com' : null, setProperty: k => budgets.push(k)
}) }
function sendUsage(usage) {
  const contents = JSON.stringify({ schema: 1, kind: 'usage', installId: '2'.repeat(36),
    appVersion: '1', eventId: 'c'.repeat(32), summary: '', usage })
  return ctx.doPost({ postData: { contents } }).status
}
const usage = { day: '2026-12-24', daysSinceFirstLaunch: 3, protectedYesterday: true,
  protectedDays7: 2, protectedDays30: 2, protocols: ['vless'], recoveries30: 0, errors30: 0 }
const mailed = mail
assert.equal(sendUsage({ ...usage, errors30: -1 }), 400)
assert.equal(sendUsage({ ...usage, day: 'x' }), 400)
assert.equal(sendUsage(usage), 200)
assert.deepEqual(rows[1].slice(4, 12), ['2026-12-24', 3, true, 2, 2, 'vless', 0, 0])
assert.equal(mail, mailed)
assert.deepEqual(budgets, ['usage:day'])

// Daily statistics: a repeated run replaces the day's rows instead of duplicating them.
const sheets = {}
function fake(name) {
  const data = sheets[name]
  return {
    appendRow: row => data.push([...row]), setFrozenRows() {}, getLastRow: () => data.length,
    getDataRange: () => ({ getValues: () => data.map(row => [...row]) }),
    getRange: (start, col, count, width) => ({
      getValues: () => data.slice(start - 1, start - 1 + count).map(row => row.slice(0, width)),
      setValues: values => values.forEach((row, i) => { data[start - 1 + i] = [...row] }),
      clearContent: () => data.splice(start - 1, count)
    })
  }
}
ctx.SpreadsheetApp = { getActiveSpreadsheet: () => ({
  getSheetByName: name => sheets[name] ? fake(name) : null,
  insertSheet: name => { sheets[name] = []; return fake(name) }
}) }
ctx.UrlFetchApp = { fetch: () => ({ getContentText: () => JSON.stringify([
  { tag_name: 'v1', draft: false, assets: [{ name: 'a.zip', download_count: 5 }] },
  { tag_name: 'v2', draft: true, assets: [{ name: 'a.zip', download_count: 9 }] }
]) }) }
const now = new Date()
sheets.Usage = [[], [now, 'one', '', '', '', 40], [new Date(now - 3 * 86400000), 'two', '', '', '', 1]]
ctx.collectStats()
ctx.collectStats()
assert.deepEqual(sheets.Downloads.slice(1), [['day', 'v1', 'a.zip', 5]])
assert.deepEqual(sheets.Active.slice(1), [['day', 1, 2, 2, 1, 1]])
assert.equal(sheets.Traffic, undefined)
