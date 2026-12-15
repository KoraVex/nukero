/**
 * VPNGuard feedback receiver (ADR 0009).
 *
 * Deployed by the owner as a Google Apps Script web app (Execute as: Me, Who has access: Anyone).
 * Every accepted record is appended to a sheet of the bound spreadsheet and mailed to the address in
 * the script property NOTIFY_EMAIL. The address never appears in code, in the app or in responses.
 *
 * Record kinds: "feedback" (rating + comment), "crash" (crash summary), "errors" (daily error digest).
 */

var MAX_BODY_BYTES = 64 * 1024;
var MAX_TEXT = 8000;
var PER_INSTALL_PER_HOUR = 10;
var GLOBAL_PER_DAY = 300;
var KINDS = { feedback: 'Feedback', crash: 'Crashes', errors: 'Errors' };
var HEADERS = {
  Feedback: ['received', 'install', 'appVersion', 'macOS', 'rating', 'comment', 'replyTo', 'summary', 'diagnostics'],
  Crashes: ['received', 'install', 'appVersion', 'macOS', 'process', 'crashedAt', 'exception', 'frames', 'summary'],
  Errors: ['received', 'install', 'appVersion', 'macOS', 'count', 'entries', 'summary']
};

function doPost(e) {
  try {
    var raw = e && e.postData ? e.postData.contents : '';
    if (!raw || raw.length > MAX_BODY_BYTES) return reply_(413, 'too large');
    var rec = JSON.parse(raw);
    var problem = validate_(rec);
    if (problem) return reply_(400, problem);
    if (!allow_(rec.installId)) return reply_(429, 'rate limited');

    var sheetName = KINDS[rec.kind];
    var row = rowFor_(rec);
    sheet_(sheetName).appendRow(row.map(cell_));
    notify_(rec);
    return reply_(200, 'ok');
  } catch (err) {
    return reply_(400, 'bad request');
  }
}

function doGet() {
  return reply_(200, 'VPNGuard feedback receiver');
}

function validate_(rec) {
  if (!rec || typeof rec !== 'object') return 'not an object';
  if (rec.schema !== 1) return 'schema';
  if (!KINDS.hasOwnProperty(rec.kind)) return 'kind';
  if (!/^[0-9A-Fa-f-]{36}$/.test(String(rec.installId || ''))) return 'installId';
  if (typeof rec.appVersion !== 'string' || rec.appVersion.length > 40) return 'appVersion';
  if (rec.kind === 'feedback') {
    var r = rec.rating;
    if (typeof r !== 'number' || r % 1 !== 0 || r < 1 || r > 5) return 'rating';
  }
  return null;
}

function allow_(installId) {
  var lock = LockService.getScriptLock();
  lock.waitLock(5000);
  try {
    var cache = CacheService.getScriptCache();
    var key = 'i:' + installId;
    var n = Number(cache.get(key) || 0);
    if (n >= PER_INSTALL_PER_HOUR) return false;

    var props = PropertiesService.getScriptProperties();
    var day = Utilities.formatDate(new Date(), 'UTC', 'yyyy-MM-dd');
    var dayKey = 'day:' + day;
    var total = Number(props.getProperty(dayKey) || 0);
    if (total >= GLOBAL_PER_DAY) return false;

    cache.put(key, String(n + 1), 3600);
    props.setProperty(dayKey, String(total + 1));
    return true;
  } finally {
    lock.releaseLock();
  }
}

function rowFor_(rec) {
  var common = [new Date(), rec.installId, rec.appVersion, text_(rec.macOSVersion, 80)];
  var summary = text_(rec.summary, MAX_TEXT);
  if (rec.kind === 'feedback') {
    return common.concat([rec.rating, text_(rec.comment, 4000), text_(rec.replyTo, 200), summary, text_(rec.diagnostics, 40000)]);
  }
  if (rec.kind === 'crash') {
    var c = rec.crash || {};
    return common.concat([text_(c.process, 60), text_(c.crashedAt, 40), text_(c.exception, 300), text_((c.frames || []).join('\n'), MAX_TEXT), summary]);
  }
  var entries = rec.errors || [];
  return common.concat([entries.length, text_(entries.join('\n'), MAX_TEXT), summary]);
}

function notify_(rec) {
  var to = PropertiesService.getScriptProperties().getProperty('NOTIFY_EMAIL');
  if (!to || MailApp.getRemainingDailyQuota() < 1) return;
  if (rec.kind === 'errors') return; // digests are only kept in the sheet
  var subject, body;
  if (rec.kind === 'feedback') {
    var stars = new Array(rec.rating + 1).join('★') + new Array(6 - rec.rating).join('☆');
    subject = '[VPNGuard] ' + stars + ' — отзыв v' + rec.appVersion;
    body = 'Оценка: ' + stars + ' (' + rec.rating + '/5)\n\n' +
      'Комментарий:\n' + (text_(rec.comment, 4000) || '—') + '\n\n' +
      'Почта для ответа: ' + (text_(rec.replyTo, 200) || 'не указана') + '\n\n' +
      'Сводка:\n' + text_(rec.summary, MAX_TEXT);
    if (rec.diagnostics) body += '\n\nДиагностика:\n' + text_(rec.diagnostics, 40000);
  } else {
    var c = rec.crash || {};
    subject = '[VPNGuard] краш ' + text_(c.process, 60) + ' v' + rec.appVersion;
    body = 'Процесс: ' + text_(c.process, 60) + '\nВремя: ' + text_(c.crashedAt, 40) +
      '\nИсключение: ' + text_(c.exception, 300) + '\n\nКадры:\n' + text_((c.frames || []).join('\n'), MAX_TEXT) +
      '\n\nСводка:\n' + text_(rec.summary, MAX_TEXT);
  }
  var options = {};
  var replyTo = text_(rec.replyTo, 200);
  if (rec.kind === 'feedback' && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(replyTo)) options.replyTo = replyTo;
  MailApp.sendEmail(to, subject, body, options);
}

function sheet_(name) {
  var ss = SpreadsheetApp.getActiveSpreadsheet();
  var sh = ss.getSheetByName(name);
  if (!sh) {
    sh = ss.insertSheet(name);
    sh.appendRow(HEADERS[name]);
    sh.setFrozenRows(1);
  }
  return sh;
}

function text_(value, max) {
  if (value === null || value === undefined) return '';
  return String(value).slice(0, max);
}

/** Neutralises spreadsheet formulas in user-controlled strings. */
function cell_(value) {
  if (typeof value === 'string' && /^[=+\-@\t\r]/.test(value)) return "'" + value;
  return value;
}

function reply_(status, message) {
  return ContentService.createTextOutput(JSON.stringify({ ok: status === 200, status: status, message: message }))
    .setMimeType(ContentService.MimeType.JSON);
}
