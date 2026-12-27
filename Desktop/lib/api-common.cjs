"use strict";

// Only errors authored here or by the protocol adapters can reach IPC.
class APIError extends Error {}

// The editor and transport must accept exactly the same IDs, including
// namespaces, case-sensitive version tags and local model names.
const modelID = value => typeof value === "string" &&
  /^[A-Za-z0-9_][A-Za-z0-9_.+:/@~\[\]-]*$/u.test(value) &&
  value.split("/").every(part => part && part !== "." && part !== "..");

function check(signal) {
  if (!signal?.aborted) return;
  const error = new APIError("本轮已停止。");
  error.name = "AbortError";
  error.code = "ABORT_ERR";
  throw error;
}

function failure(error, signal) {
  check(signal);
  if (error instanceof APIError) return error;
  return new APIError("模型接口返回的数据不完整，请检查地址、协议和模型。");
}

function expect(value) {
  if (!value) throw new APIError("模型接口返回的数据格式有误，请检查协议。");
}

function object(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function redact(text, key) {
  return key ? text.replaceAll(key, "〔密钥已隐藏〕") : text;
}

// A provider can echo a header split across arbitrary stream chunks. Retain
// only the unconfirmed prefix instead of holding an entire answer until EOF.
function output(key, onText, signal) {
  let pending = "";
  let text = "";
  function emit(value) {
    check(signal);
    if (value) {
      text += value;
      onText(value);
      check(signal);
    }
  }
  return {
    write(value) {
      expect(typeof value === "string");
      if (!key) return emit(value);
      const clean = redact(pending + value, key);
      let keep = Math.min(clean.length, key.length - 1);
      while (keep && !clean.endsWith(key.slice(0, keep))) keep--;
      const end = clean.length - keep;
      // A failed consumer must not be called again during error cleanup.
      pending = "";
      emit(clean.slice(0, end));
      pending = clean.slice(end);
    },
    finish() {
      const tail = pending;
      pending = "";
      emit(tail);
      return text;
    },
  };
}

module.exports = { APIError, check, expect, failure, object, output, redact, modelID };
