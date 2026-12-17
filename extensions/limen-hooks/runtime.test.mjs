import assert from "node:assert/strict";
import test from "node:test";

import { createLimenHooks } from "./runtime.mjs";

async function waitFor(predicate) {
  for (let attempt = 0; attempt < 100; attempt += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 1));
  }
  assert.fail("condition was not reached");
}

function fakeSpawn(answers = {}) {
  const calls = [];
  const spawn = (command, args, options) => {
    const call = { command, args, options, payload: null };
    calls.push(call);
    const listeners = {};
    const stdout = {};
    const finish = () => {
      queueMicrotask(() => {
        const answer = answers[call.payload?.hook_event_name];
        if (answer) {
          stdout.data?.(
            JSON.stringify({
              hookSpecificOutput: {
                hookEventName: call.payload.hook_event_name,
                additionalContext: answer,
              },
            }),
          );
        }
        listeners.close?.(0);
      });
    };
    return {
      stdin: {
        end(text) {
          call.payload = JSON.parse(text);
          finish();
        },
      },
      stdout: {
        setEncoding() {},
        on(event, handler) {
          stdout[event] = handler;
        },
      },
      on(event, handler) {
        listeners[event] = handler;
      },
    };
  };
  return { spawn, calls };
}

function fakePi() {
  const handlers = new Map();
  return {
    handlers,
    on(event, handler) {
      handlers.set(event, handler);
    },
  };
}

function fakeContext(sessionFile) {
  return {
    model: { id: "gpt-5.6-luna" },
    sessionManager: {
      getSessionId: () => "session-7",
      getCwd: () => "/project",
      getSessionFile: () => sessionFile,
    },
    getContextUsage: () => ({ tokens: 48135, contextWindow: 258400, percent: 19 }),
  };
}

function assistant(stopReason, ...content) {
  return { role: "assistant", stopReason, content };
}

test("Hooks translate every Pi event onto the canonical shape", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn({ UserPromptSubmit: "focus: limen-usage.el:12" });
  const context = fakeContext();

  await createLimenHooks({
    env: { LIMEN_PROVIDER: "omp", LIMEN_COMMAND: "/usr/local/bin/limen" },
    spawn: hooks.spawn,
  })(pi);

  await pi.handlers.get("session_start")({ type: "session_start", reason: "new" }, context);
  await pi.handlers.get("tool_call")(
    { type: "tool_call", toolName: "edit", toolCallId: "call-1", input: { path: "/project/a.el" } },
    context,
  );
  await pi.handlers.get("tool_result")(
    { type: "tool_result", toolName: "edit", toolCallId: "call-1", input: { path: "/project/a.el" } },
    context,
  );
  await pi.handlers.get("agent_settled")({ type: "agent_settled" }, context);
  await pi.handlers.get("model_select")(
    { type: "model_select", model: { id: "claude-opus-5" } },
    context,
  );
  const injected = await pi.handlers.get("before_agent_start")(
    { type: "before_agent_start", prompt: "fix the column" },
    context,
  );
  await pi.handlers.get("session_shutdown")({ type: "session_shutdown", reason: "quit" }, context);
  await waitFor(() => hooks.calls.length === 7 && hooks.calls.every(({ payload }) => payload));

  const payloads = hooks.calls.map(({ payload }) => payload);
  assert.deepEqual(
    payloads.map(({ hook_event_name }) => hook_event_name),
    [
      "SessionStart",
      "PreToolUse",
      "PostToolUse",
      "Stop",
      "PostModelSwitch",
      "UserPromptSubmit",
      "SessionEnd",
    ],
  );
  for (const call of hooks.calls) {
    assert.equal(call.command, "/usr/local/bin/limen");
    assert.deepEqual(call.args, ["hook", "omp"]);
    assert.equal(call.payload.session_id, "session-7");
    assert.equal(call.payload.cwd, "/project");
  }

  const [start, pre, post, stop, switched, prompt, end] = payloads;
  assert.equal(start.source, "clear");
  assert.equal(start.model, "gpt-5.6-luna");
  assert.equal(pre.tool_name, "edit");
  assert.equal(pre.tool_use_id, "call-1");
  assert.equal(post.tool_input.file_path, "/project/a.el");
  assert.equal(stop.context_tokens, 48135);
  assert.equal(stop.context_window, 258400);
  assert.equal(stop.stop_hook_active, false);
  assert.equal(switched.to_model, "claude-opus-5");
  assert.equal(prompt.prompt, "fix the column");
  assert.equal(end.reason, "quit");

  assert.equal(injected.message.customType, "limen-hook-context");
  assert.equal(injected.message.content, "focus: limen-usage.el:12");
});

test("Hooks fire without any Emacs route and inject nothing unanswered", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();

  await createLimenHooks({ env: { LIMEN_PROVIDER: "pi" }, spawn: hooks.spawn })(pi);
  const injected = await pi.handlers.get("before_agent_start")(
    { type: "before_agent_start", prompt: "carry on" },
    fakeContext(),
  );

  assert.equal(injected, undefined);
  assert.equal(hooks.calls.length, 1);
  assert.deepEqual(hooks.calls[0].args, ["hook", "pi"]);
});

test("Hooks name the harness they run under when nothing else does", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();

  await createLimenHooks({ env: {}, harness: "omp", spawn: hooks.spawn })(pi);
  await pi.handlers.get("agent_settled")({ type: "agent_settled" }, fakeContext());
  await waitFor(() => hooks.calls.length === 1);

  assert.deepEqual(hooks.calls[0].args, ["hook", "omp"]);
  assert.equal(hooks.calls[0].command, "limen");
});

test("Hooks register once when the module is loaded twice", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();
  const build = () => createLimenHooks({ env: { LIMEN_PROVIDER: "omp" }, spawn: hooks.spawn });

  await build()(pi);
  const registered = [...pi.handlers.keys()];
  await build()(pi);

  assert.deepEqual([...pi.handlers.keys()], registered);
  await pi.handlers.get("agent_settled")({ type: "agent_settled" }, fakeContext());
  await waitFor(() => hooks.calls.length > 0);
  assert.equal(hooks.calls.length, 1);
});

test("Hooks carry one prompt id through a turn, with its transcript and answer", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();
  const context = fakeContext("/sessions/session-7.jsonl");
  const fire = (event, fields = {}) => pi.handlers.get(event)({ type: event, ...fields }, context);

  await createLimenHooks({ env: { LIMEN_PROVIDER: "pi" }, spawn: hooks.spawn })(pi);
  await fire("session_start", { reason: "startup" });
  await fire("before_agent_start", { prompt: "[a1] fix the column" });
  await fire("tool_call", { toolName: "edit", toolCallId: "call-1", input: {} });
  await fire("tool_result", { toolName: "edit", toolCallId: "call-1", input: {} });
  await fire("agent_end", {
    messages: [
      { role: "user", content: "[a1] fix the column" },
      assistant("toolUse", { type: "toolCall", id: "call-1" }),
      { role: "toolResult", content: [{ type: "text", text: "ok" }] },
      assistant(
        "stop",
        { type: "thinking", thinking: "done?" },
        { type: "text", text: "Fixed " },
        { type: "text", text: "the column.\n" },
      ),
      assistant("error", { type: "toolCall", id: "call-2" }),
    ],
  });
  await fire("agent_settled", { aborted: false });
  await fire("before_agent_start", { prompt: "again" });
  await fire("agent_settled", { aborted: true });
  await fire("session_shutdown", { reason: "quit" });
  await waitFor(() => hooks.calls.length === 8 && hooks.calls.every(({ payload }) => payload));

  const [start, prompt, pre, post, stop, second, secondStop, end] = hooks.calls.map(
    ({ payload }) => payload,
  );
  assert.equal(typeof prompt.prompt_id, "string");
  assert.notEqual(prompt.prompt_id, "");
  for (const payload of [pre, post, stop]) assert.equal(payload.prompt_id, prompt.prompt_id);
  assert.equal(stop.last_assistant_message, "Fixed the column.");

  assert.equal(typeof second.prompt_id, "string");
  assert.notEqual(second.prompt_id, prompt.prompt_id);
  assert.equal(secondStop.prompt_id, second.prompt_id);
  assert.equal("last_assistant_message" in secondStop, false);

  assert.equal("prompt_id" in start, false);
  assert.equal("prompt_id" in end, false);
  for (const { payload } of hooks.calls) {
    assert.equal(payload.transcript_path, "/sessions/session-7.jsonl");
  }
});

test("Hooks leave out what the harness does not expose", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();
  const context = fakeContext(undefined);
  delete context.sessionManager.getSessionFile;

  await createLimenHooks({ env: { LIMEN_PROVIDER: "omp" }, spawn: hooks.spawn })(pi);
  await pi.handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "go" }, context);
  await pi.handlers.get("agent_end")(
    { type: "agent_end", messages: [assistant("aborted", { type: "text", text: "  " })] },
    context,
  );
  await pi.handlers.get("agent_settled")({ type: "agent_settled" }, context);
  await waitFor(() => hooks.calls.length === 2 && hooks.calls.every(({ payload }) => payload));

  const [prompt, stop] = hooks.calls.map(({ payload }) => payload);
  assert.equal(stop.prompt_id, prompt.prompt_id);
  for (const payload of [prompt, stop]) assert.equal("transcript_path" in payload, false);
  assert.equal("last_assistant_message" in stop, false);
});

test("Hooks stop an Oh My Pi turn at its final agent_end, once", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();
  const context = fakeContext("/sessions/omp-1.jsonl");
  const fire = (event, fields = {}) => pi.handlers.get(event)({ type: event, ...fields }, context);

  await createLimenHooks({ env: { LIMEN_PROVIDER: "omp" }, spawn: hooks.spawn })(pi);
  await fire("before_agent_start", { prompt: "[b2] rename it" });
  await fire("agent_end", { willContinue: true, messages: [] });
  await fire("agent_end", { messages: [assistant("stop", { type: "text", text: "Renamed." })] });
  await fire("agent_settled", { aborted: false });
  await waitFor(() => hooks.calls.length === 2 && hooks.calls.every(({ payload }) => payload));

  const [prompt, stop] = hooks.calls.map(({ payload }) => payload);
  assert.equal(stop.hook_event_name, "Stop");
  assert.equal(stop.prompt_id, prompt.prompt_id);
  assert.equal(stop.last_assistant_message, "Renamed.");
});

test("Hooks answer with the last agent_end alone, even when it holds no text", async () => {
  const pi = fakePi();
  const hooks = fakeSpawn();
  const context = fakeContext("/sessions/session-7.jsonl");
  const fire = (event, fields = {}) => pi.handlers.get(event)({ type: event, ...fields }, context);

  await createLimenHooks({ env: { LIMEN_PROVIDER: "pi" }, spawn: hooks.spawn })(pi);
  await fire("before_agent_start", { prompt: "[d4] check it" });
  await fire("agent_end", { messages: [assistant("stop", { type: "text", text: "Earlier." })] });
  await fire("agent_end", { messages: [assistant("error", { type: "toolCall", id: "call-3" })] });
  await fire("agent_settled", { aborted: false });
  await waitFor(() => hooks.calls.length === 2 && hooks.calls.every(({ payload }) => payload));

  const [, stop] = hooks.calls.map(({ payload }) => payload);
  assert.equal(stop.hook_event_name, "Stop");
  assert.equal("last_assistant_message" in stop, false);
});

test("Hooks stop an aborted turn without its partial answer", async () => {
  for (const provider of ["pi", "omp"]) {
    const pi = fakePi();
    const hooks = fakeSpawn();
    const context = fakeContext("/sessions/aborted.jsonl");
    const fire = (event, fields = {}) =>
      pi.handlers.get(event)({ type: event, ...fields }, context);

    await createLimenHooks({ env: { LIMEN_PROVIDER: provider }, spawn: hooks.spawn })(pi);
    await fire("before_agent_start", { prompt: "[c3] explain it" });
    await fire("agent_end", {
      messages: [assistant("aborted", { type: "text", text: "The column is" })],
    });
    await fire("agent_settled", { aborted: true });
    await waitFor(() => hooks.calls.length === 2 && hooks.calls.every(({ payload }) => payload));

    const [prompt, stop] = hooks.calls.map(({ payload }) => payload);
    assert.equal(stop.hook_event_name, "Stop", provider);
    assert.equal(stop.prompt_id, prompt.prompt_id, provider);
    assert.equal("last_assistant_message" in stop, false, provider);
  }
});

function fakeTerminal() {
  const written = [];
  return { written, write: (text) => written.push(text) };
}

async function statusRun(env, harness = "pi") {
  const pi = fakePi();
  const terminal = fakeTerminal();
  await createLimenHooks({ env, harness, spawn: fakeSpawn().spawn, write: terminal.write })(pi);
  const context = fakeContext();
  await pi.handlers.get("session_start")({ type: "session_start", reason: "startup" }, context);
  await pi.handlers.get("before_agent_start")({ type: "before_agent_start", prompt: "go" }, context);
  await pi.handlers.get("ui_prompt_start")(
    { type: "ui_prompt_start", kind: "confirm", title: "Allow rm?" },
    context,
  );
  await pi.handlers.get("ui_prompt_end")({ type: "ui_prompt_end" }, context);
  await pi.handlers.get("ui_prompt_start")({ type: "ui_prompt_start", kind: "select" }, context);
  await pi.handlers.get("ui_prompt_end")({ type: "ui_prompt_end" }, context);
  await pi.handlers.get("agent_settled")({ type: "agent_settled" }, context);
  await pi.handlers.get("session_shutdown")({ type: "session_shutdown", reason: "quit" }, context);
  return terminal.written;
}

test("Status reaches an hc terminal as OSC 7501 through a turn", async () => {
  const written = await statusRun({ HC_TERMINAL_ID: "t-1" });
  const title = Buffer.from("Allow rm?").toString("base64");

  assert.deepEqual(written, [
    "\x1b]7501;state=idle:app=pi\x1b\\",
    "\x1b]7501;state=working:app=pi\x1b\\",
    `\x1b]7501;state=blocked:kind=permission:app=pi:title=${title}\x1b\\`,
    "\x1b]7501;state=working:app=pi\x1b\\",
    "\x1b]7501;state=blocked:kind=question:app=pi\x1b\\",
    "\x1b]7501;state=working:app=pi\x1b\\",
    "\x1b]7501;state=done:app=pi\x1b\\",
    "\x1b]7501;state=clear:app=pi\x1b\\",
  ]);
});

test("Status stays silent outside an hc terminal and under Oh My Pi", async () => {
  assert.deepEqual(await statusRun({}), []);
  assert.deepEqual(await statusRun({ HC_TERMINAL_ID: "t-1" }, "omp"), []);
});
