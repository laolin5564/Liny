"use strict";

// Only errors authored here or by the protocol adapters can reach IPC.
class APIError extends Error {}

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
      pending = "";
      for (let i = Math.min(clean.length, key.length - 1); i > 0; i--) {
        if (clean.endsWith(key.slice(0, i))) {
          pending = clean.slice(-i);
          break;
        }
      }
      emit(clean.slice(0, clean.length - pending.length));
    },
    finish() {
      emit(pending);
      pending = "";
      return text;
    },
  };
}

module.exports = { APIError, check, expect, failure, object, output, redact };
