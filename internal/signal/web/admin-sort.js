// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

"use strict";

// Raw sort keys are independent of table formatting. IP keys are fixed-width
// hexadecimal so IPv6 does not lose precision in a JavaScript Number.
const adminSort = (() => {
  function ipKey(address) {
    if (!address) return null;
    if (!address.includes(":")) {
      return "4" + address.split(".").map(v => Number(v).toString(16).padStart(2, "0")).join("");
    }
    const [left, right] = address.split("::");
    const a = left ? left.split(":") : [];
    const b = right ? right.split(":") : [];
    return "6" + [...a, ...Array(8 - a.length - b.length).fill("0"), ...b]
      .map(v => v.padStart(4, "0")).join("").toLowerCase();
  }

  function versionKey(raw) {
    if (typeof raw !== "string") return null;
    const match = raw.match(/^(\d+)\.(\d+)\.(\d+)(?:\s*\(([^)]+)\))?$/);
    if (!match) return null;
    return [Number(match[1]), Number(match[2]), Number(match[3]), match[4] || ""];
  }

  function compareVersion(a, b) {
    for (let i = 0; i < 3; i++) {
      if (a[i] !== b[i]) return a[i] - b[i];
    }
    return a[3].localeCompare(b[3], "en", {numeric: true});
  }

  function next(previous, field, numeric) {
    const first = numeric ? "desc" : "asc";
    if (previous?.field !== field) return {field, order: first};
    if (previous.order !== first) return null;
    return {field, order: first === "asc" ? "desc" : "asc"};
  }

  function sort(rows, state, key) {
    if (!state) return rows;
    const empty = v => v == null || v === "" || v === "未知" || v === "—" || v === "unknown";
    const ip = state.field.endsWith("Ip");
    const ver = state.field.endsWith("Version");
    const keyed = rows.map(row => {
      const value = key(row);
      if (empty(value)) return {row, value: null};
      if (ip) return {row, value: ipKey(value)};
      if (ver) return {row, value: versionKey(value) ?? value};
      return {row, value};
    });
    keyed.sort(({value: a}, {value: b}) => {
      if (a === b) return 0;
      if (a === null) return 1;
      if (b === null) return -1;
      if (ip && a[0] !== b[0]) return a[0] < b[0] ? -1 : 1;
      if (Array.isArray(a) !== Array.isArray(b)) return Array.isArray(a) ? -1 : 1;
      const diff = Array.isArray(a) ? compareVersion(a, b)
        : ip ? (a < b ? -1 : 1)
        : typeof a === "string" ? a.localeCompare(b, "zh", {numeric: true}) : a - b;
      return state.order === "desc" ? -diff : diff;
    });
    return keyed.map(item => item.row);
  }
  return {next, sort};
})();
if (typeof module !== "undefined") module.exports = adminSort;
