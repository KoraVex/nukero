/**
 * Nukero feedback receiver (ADR 0009).
 *
 * Deployed by the owner as a Google Apps Script web app (Execute as: Me, Who has access: Anyone).
 * Every accepted record is appended to a sheet of the bound spreadsheet and mailed to the address in
 * the script property NOTIFY_EMAIL. The address never appears in code, in the app or in responses.
 *
 * The file is pure ASCII (non-ASCII text as \u escapes) so copying it through any clipboard
 * or editor encoding cannot corrupt the Russian mail text.
 *
 * Record kinds: "feedback" (rating + comment), "crash" (crash summary), "errors" (daily error digest),
 * "usage" (daily counters from installs that agreed to anonymous statistics).
 *
 * Optional owner statistics: run installStatsTrigger once; collectStats then records GitHub download
 * counts (and repository traffic when the script property GITHUB_TOKEN is set) and active installs.
 */

var MAX_BODY_BYTES = 64 * 1024;
var MAX_TEXT = 8000;
var PER_INSTALL_PER_HOUR = 10;
var GLOBAL_PER_DAY = 300;
// Usage records have their own budget so they never crowd out feedback and crashes.
var USAGE_PER_DAY = 5000;
var REPO = 'KoraVex/nukero';
var KINDS = { feedback: 'Feedback', crash: 'Crashes', errors: 'Errors', usage: 'Usage' };
var HEADERS = {
  Feedback: ['received', 'install', 'appVersion', 'macOS', 'rating', 'comment', 'replyTo', 'summary', 'diagnostics'],
  Crashes: ['received', 'install', 'appVersion', 'macOS', 'process', 'crashedAt', 'exception', 'frames', 'summary'],
  Errors: ['received', 'install', 'appVersion', 'macOS', 'count', 'entries', 'summary'],
  Usage: ['received', 'install', 'appVersion', 'macOS', 'day', 'daysSinceFirstLaunch', 'protectedYesterday',
    'protectedDays7', 'protectedDays30', 'protocols', 'recoveries30', 'errors30'],
  Downloads: ['day', 'release', 'asset', 'totalDownloads'],
  Traffic: ['day', 'kind', 'count', 'uniques'],
  Active: ['day', 'dau', 'wau', 'mau', 'mauOlderThan7d', 'mauOlderThan30d']
};

function doPost(e) {
  try {
    var raw = e && e.postData ? e.postData.contents : '';
    if (!raw || raw.length > MAX_BODY_BYTES) return reply_(413, 'too large');
    var rec = JSON.parse(raw);
    var problem = validate_(rec);
    if (problem) return reply_(400, problem);
    var lock = LockService.getScriptLock();
    lock.waitLock(5000);
    try {
      var name = KINDS[rec.kind];
      var sh = sheet_(name);
      var col = HEADERS[name].length + 1;
      var header = sh.getRange(1, col);
      if (!header.getValue()) header.setValue('eventId');
      else if (header.getValue() !== 'eventId') throw Error('unexpected schema');
      var count = sh.getLastRow() - 1;
      if (rec.eventId && count > 0 && sh.getRange(2, col, count, 1)
          .createTextFinder(rec.eventId).matchEntireCell(true).findNext()) return reply_(200, 'ok');
      if (!allow_(rec.installId, rec.kind)) return reply_(429, 'rate limited');
      sh.appendRow(rowFor_(rec).concat([rec.eventId || '']).map(cell_));
      SpreadsheetApp.flush();
    } finally {
      lock.releaseLock();
    }
    try { notify_(rec); } catch (mailError) { /* Already accepted. */ }

    return reply_(200, 'ok');
  } catch (err) {
    return reply_(400, 'bad request');
  }
}

function doGet() {
  return reply_(200, 'Nukero feedback receiver');
}

function validate_(rec) {
  if (!rec || typeof rec !== 'object') return 'not an object';
  if (rec.schema !== 1) return 'schema';
  if (!KINDS.hasOwnProperty(rec.kind)) return 'kind';
  if (!/^[0-9A-Fa-f-]{36}$/.test(String(rec.installId || ''))) return 'installId';
  if (rec.eventId !== undefined && (typeof rec.eventId !== 'string' ||
      !/^[0-9a-f]{32}$/.test(rec.eventId))) return 'eventId';
  if (typeof rec.appVersion !== 'string' || rec.appVersion.length > 40) return 'appVersion';
  if (rec.kind === 'feedback') {
    var r = rec.rating;
    if (typeof r !== 'number' || r % 1 !== 0 || r < 1 || r > 5) return 'rating';
  }
  if (rec.kind === 'usage') {
    var u = rec.usage;
    if (!u || typeof u !== 'object' || !/^\d{4}-\d{2}-\d{2}$/.test(String(u.day))) return 'usage';
    var numbers = [u.daysSinceFirstLaunch, u.protectedDays7, u.protectedDays30, u.recoveries30, u.errors30];
    for (var i = 0; i < numbers.length; i++) {
      if (typeof numbers[i] !== 'number' || numbers[i] % 1 !== 0 || numbers[i] < 0 || numbers[i] > 1000000) return 'usage';
    }
    if (typeof u.protectedYesterday !== 'boolean' || !Array.isArray(u.protocols) || u.protocols.length > 10) return 'usage';
  }
  return null;
}

// Caller holds the script lock.
function allow_(installId, kind) {
  var cache = CacheService.getScriptCache();
  var key = 'i:' + installId;
  var n = Number(cache.get(key) || 0);
  if (n >= PER_INSTALL_PER_HOUR) return false;

  var props = PropertiesService.getScriptProperties();
  var day = Utilities.formatDate(new Date(), 'UTC', 'yyyy-MM-dd');
  var dayKey = (kind === 'usage' ? 'usage:' : 'day:') + day;
  var total = Number(props.getProperty(dayKey) || 0);
  if (total >= (kind === 'usage' ? USAGE_PER_DAY : GLOBAL_PER_DAY)) return false;

  cache.put(key, String(n + 1), 3600);
  props.setProperty(dayKey, String(total + 1));
  return true;
}

function rowFor_(rec) {
  var common = [new Date(), rec.installId, rec.appVersion, text_(rec.macOSVersion, 80)];
  if (rec.kind === 'usage') {
    var u = rec.usage;
    var protocols = u.protocols.map(function (p) { return text_(p, 20); }).join(', ');
    return common.concat([u.day, u.daysSinceFirstLaunch, u.protectedYesterday, u.protectedDays7,
      u.protectedDays30, protocols, u.recoveries30, u.errors30]);
  }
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
  if (rec.kind === 'errors' || rec.kind === 'usage') return; // only kept in the sheet
  var subject, body;
  if (rec.kind === 'feedback') {
    var stars = new Array(rec.rating + 1).join('\u2605') + new Array(6 - rec.rating).join('\u2606');
    subject = '[Nukero] ' + stars + ' \u2014 \u043e\u0442\u0437\u044b\u0432 v' + rec.appVersion;
    body = '\u041e\u0446\u0435\u043d\u043a\u0430: ' + stars + ' (' + rec.rating + '/5)\n\n' +
      '\u041a\u043e\u043c\u043c\u0435\u043d\u0442\u0430\u0440\u0438\u0439:\n' + (text_(rec.comment, 4000) || '\u2014') + '\n\n' +
      '\u041f\u043e\u0447\u0442\u0430 \u0434\u043b\u044f \u043e\u0442\u0432\u0435\u0442\u0430: ' + (text_(rec.replyTo, 200) || '\u043d\u0435 \u0443\u043a\u0430\u0437\u0430\u043d\u0430') + '\n\n' +
      '\u0421\u0432\u043e\u0434\u043a\u0430:\n' + text_(rec.summary, MAX_TEXT);
    if (rec.diagnostics) body += '\n\n\u0414\u0438\u0430\u0433\u043d\u043e\u0441\u0442\u0438\u043a\u0430:\n' + text_(rec.diagnostics, 40000);
  } else {
    var c = rec.crash || {};
    subject = '[Nukero] \u043a\u0440\u0430\u0448 ' + text_(c.process, 60) + ' v' + rec.appVersion;
    body = '\u041f\u0440\u043e\u0446\u0435\u0441\u0441: ' + text_(c.process, 60) + '\n\u0412\u0440\u0435\u043c\u044f: ' + text_(c.crashedAt, 40) +
      '\n\u0418\u0441\u043a\u043b\u044e\u0447\u0435\u043d\u0438\u0435: ' + text_(c.exception, 300) + '\n\n\u041a\u0430\u0434\u0440\u044b:\n' + text_((c.frames || []).join('\n'), MAX_TEXT) +
      '\n\n\u0421\u0432\u043e\u0434\u043a\u0430:\n' + text_(rec.summary, MAX_TEXT);
  }
  var options = {};
  var replyTo = text_(rec.replyTo, 200);
  if (rec.kind === 'feedback' && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(replyTo)) options.replyTo = replyTo;
  MailApp.sendEmail(to, subject, body, options);
}

/** Run once from the editor: schedules collectStats daily and asks for the needed permissions. */
function installStatsTrigger() {
  ScriptApp.getProjectTriggers().forEach(function (t) {
    if (t.getHandlerFunction() === 'collectStats') ScriptApp.deleteTrigger(t);
  });
  ScriptApp.newTrigger('collectStats').timeBased().everyDays(1).atHour(3).create();
  collectStats();
}

function collectStats() {
  var now = new Date();
  var day = Utilities.formatDate(now, 'UTC', 'yyyy-MM-dd');
  // Each source is independent: a GitHub outage must not lose the activity row, and vice versa.
  var steps = [function () { collectDownloads_(day); }, function () { collectTraffic_(); },
    function () { collectActive_(day, now); }];
  var failures = [];
  steps.forEach(function (step) {
    try { step(); } catch (err) { failures.push(String(err.message || err)); }
  });
  if (failures.length) throw Error(failures.join('; '));
}

function github_(path) {
  var token = PropertiesService.getScriptProperties().getProperty('GITHUB_TOKEN');
  var headers = { Accept: 'application/vnd.github+json', 'User-Agent': 'nukero-stats' };
  if (token) headers.Authorization = 'Bearer ' + token;
  return JSON.parse(UrlFetchApp.fetch('https://api.github.com/repos/' + REPO + path, { headers: headers }).getContentText());
}

function collectDownloads_(day) {
  var rows = [];
  github_('/releases?per_page=100').forEach(function (release) {
    if (release.draft) return;
    release.assets.forEach(function (asset) {
      rows.push([day, release.tag_name, asset.name, asset.download_count]);
    });
  });
  replaceRows_('Downloads', rows, function (row) { return row[0] === day; });
}

// GitHub keeps only 14 days of traffic and requires a token; later runs overwrite the same days.
function collectTraffic_() {
  if (!PropertiesService.getScriptProperties().getProperty('GITHUB_TOKEN')) return;
  var rows = [];
  ['views', 'clones'].forEach(function (kind) {
    (github_('/traffic/' + kind)[kind] || []).forEach(function (item) {
      rows.push([String(item.timestamp).slice(0, 10), kind, item.count, item.uniques]);
    });
  });
  var fresh = {};
  rows.forEach(function (row) { fresh[row[0] + row[1]] = true; });
  replaceRows_('Traffic', rows, function (row) { return fresh[row[0] + row[1]]; });
}

function collectActive_(day, now) {
  var usage = sheet_('Usage').getDataRange().getValues().slice(1);
  var seen = {};
  usage.forEach(function (row) {
    var age = (now.getTime() - new Date(row[0]).getTime()) / 86400000;
    var known = seen[row[1]];
    if (!known || age < known.age) seen[row[1]] = { age: age, since: Number(row[5]) };
  });
  var installs = Object.keys(seen).map(function (id) { return seen[id]; });
  function active(days, since) {
    return installs.filter(function (i) { return i.age < days && i.since >= since; }).length;
  }
  replaceRows_('Active', [[day, active(1, 0), active(7, 0), active(30, 0), active(30, 7), active(30, 30)]],
    function (row) { return row[0] === day; });
}

/** Rewrites a statistics sheet so a second run on the same day does not duplicate rows. */
function replaceRows_(name, rows, isReplaced) {
  var sh = sheet_(name);
  var width = HEADERS[name].length;
  var last = sh.getLastRow();
  var old = last > 1 ? sh.getRange(2, 1, last - 1, width).getValues() : [];
  var kept = old.map(function (row) {
    if (row[0] instanceof Date) row[0] = Utilities.formatDate(row[0], Session.getScriptTimeZone(), 'yyyy-MM-dd');
    return row;
  }).filter(function (row) { return !isReplaced(row); });
  var next = kept.concat(rows).map(function (row) { return row.map(cell_); });
  if (next.length) sh.getRange(2, 1, next.length, width).setValues(next);
  if (old.length > next.length) sh.getRange(2 + next.length, 1, old.length - next.length, width).clearContent();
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
