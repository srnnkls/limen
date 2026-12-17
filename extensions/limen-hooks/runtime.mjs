const LOADED = Symbol.for("limen.hooks.loaded");

const SESSION_SOURCES = {
  startup: "startup",
  new: "clear",
  resume: "resume",
  fork: "fork",
};

function harnessName() {
  const path = typeof process === "undefined" ? null : process.execPath;
  const name = typeof path === "string" ? path.split("/").pop() : null;
  return name === "omp" ? "omp" : "pi";
}

function sessionFields(context) {
  const manager = context?.sessionManager;
  return {
    session_id: manager?.getSessionId?.(),
    cwd: manager?.getCwd?.() ?? context?.cwd,
    transcript_path: manager?.getSessionFile?.(),
  };
}

function textOf(message) {
  return message.content
    .filter((part) => part?.type === "text")
    .map((part) => part.text)
    .join("")
    .trim();
}

function lastAssistantText(messages) {
  const answer = [...(messages ?? [])]
    .reverse()
    .find(
      (message) =>
        message?.role === "assistant" &&
        Array.isArray(message.content) &&
        (message.stopReason === "stop" || textOf(message) !== ""),
    );
  const text = answer ? textOf(answer) : "";
  return text === "" ? undefined : text;
}

function abortedRun(messages) {
  const final = [...(messages ?? [])].reverse().find((message) => message?.role === "assistant");
  return final?.stopReason === "aborted";
}

function createTurn() {
  let promptId;
  let answer;
  const fields = () => (promptId === undefined ? {} : { prompt_id: promptId });
  return {
    fields,
    start() {
      promptId = crypto.randomUUID();
      answer = undefined;
    },
    end(messages) {
      answer = lastAssistantText(messages) ?? answer;
    },
    settle(aborted) {
      const settled = { ...fields(), last_assistant_message: aborted ? undefined : answer };
      promptId = undefined;
      answer = undefined;
      return settled;
    },
  };
}

function usageFields(context) {
  const usage = context?.getContextUsage?.();
  if (!usage || typeof usage.tokens !== "number") return {};
  return {
    context_tokens: usage.tokens,
    ...(typeof usage.contextWindow === "number"
      ? { context_window: usage.contextWindow }
      : {}),
  };
}

function editFields(input) {
  if (!input || typeof input !== "object") return {};
  const path = typeof input.path === "string" ? input.path : undefined;
  return { tool_input: path ? { ...input, file_path: path } : input };
}

const PROMPT_KINDS = { confirm: "permission" };

function base64(text) {
  return Buffer.from(text, "utf8").toString("base64");
}

export function statusSequence(state, { kind, app, title } = {}) {
  const fields = [`state=${state}`];
  if (kind) fields.push(`kind=${kind}`);
  if (app) fields.push(`app=${app}`);
  if (title) fields.push(`title=${base64(title)}`);
  return `\x1b]7501;${fields.join(":")}\x1b\\`;
}

function terminalWriter() {
  const stdout = typeof process === "undefined" ? null : process.stdout;
  return stdout?.isTTY ? (text) => stdout.write(text) : null;
}

export function createStatusReporter(options = {}) {
  const env = options.env ?? process.env;
  const harness = options.harness ?? harnessName();
  const write =
    env.HC_TERMINAL_ID && harness === "pi" ? (options.write ?? terminalWriter()) : null;
  let settled = "idle";

  const report = (state, fields) => {
    if (!write) return;
    try {
      write(statusSequence(state, { app: harness, ...fields }));
    } catch {}
  };
  return {
    settle(state) {
      settled = state;
      report(state);
    },
    block(kind, title) {
      report("blocked", { kind: PROMPT_KINDS[kind] ?? "question", title });
    },
    unblock() {
      report(settled);
    },
    clear() {
      report("clear");
    },
  };
}

export function createHookCaller(options = {}) {
  const env = options.env ?? process.env;
  const provider = env.LIMEN_PROVIDER ?? options.harness ?? harnessName();
  const command = env.LIMEN_COMMAND ?? "limen";
  let loading;
  const spawned = () =>
    options.spawn
      ? Promise.resolve(options.spawn)
      : (loading ??= import("node:child_process")
          .then((module) => module.spawn)
          .catch(() => null));

  return async function callHook(event, fields) {
    const spawn = await spawned();
    if (!spawn) return null;
    return new Promise((resolve) => {
      let child;
      try {
        child = spawn(command, ["hook", provider], {
          env,
          stdio: ["pipe", "pipe", "ignore"],
        });
      } catch {
        resolve(null);
        return;
      }
      let answer = "";
      child.stdout?.setEncoding?.("utf8");
      child.stdout?.on?.("data", (chunk) => {
        answer += chunk;
      });
      child.on?.("error", () => resolve(null));
      child.on?.("close", () => {
        try {
          const context = JSON.parse(answer)?.hookSpecificOutput?.additionalContext;
          resolve(typeof context === "string" && context !== "" ? context : null);
        } catch {
          resolve(null);
        }
      });
      child.stdin?.end?.(JSON.stringify({ hook_event_name: event, ...fields }));
    });
  };
}

export function createLimenHooks(options = {}) {
  const callTurnHook = createHookCaller(options);
  const status = createStatusReporter(options);
  const turn = createTurn();
  const callHook = (event, fields) => callTurnHook(event, { ...turn.fields(), ...fields });
  const env = options.env ?? process.env;
  const endsAtAgentEnd = (env.LIMEN_PROVIDER ?? options.harness ?? harnessName()) === "omp";
  let stoppedAtEnd = false;
  const stop = (context, aborted) => {
    status.settle("done");
    callHook("Stop", {
      stop_hook_active: false,
      ...sessionFields(context),
      ...usageFields(context),
      ...turn.settle(aborted),
    });
  };

  return async function limenHooks(pi) {
    if (pi[LOADED]) return;
    pi[LOADED] = true;

    pi.on("session_start", (event, context) => {
      status.settle("idle");
      return callHook("SessionStart", {
        source: SESSION_SOURCES[event?.reason] ?? "startup",
        model: context?.model?.id,
        ...sessionFields(context),
        ...usageFields(context),
      });
    });

    pi.on("before_agent_start", async (event, context) => {
      status.settle("working");
      stoppedAtEnd = false;
      turn.start();
      const answer = await callHook("UserPromptSubmit", {
        prompt: event?.prompt,
        ...sessionFields(context),
      });
      if (!answer) return undefined;
      return {
        message: { customType: "limen-hook-context", content: answer, display: true },
      };
    });

    pi.on("tool_call", (event, context) => {
      callHook("PreToolUse", {
        tool_name: event?.toolName,
        tool_use_id: event?.toolCallId,
        ...editFields(event?.input),
        ...sessionFields(context),
      });
    });

    pi.on("tool_result", (event, context) => {
      callHook("PostToolUse", {
        tool_name: event?.toolName,
        tool_use_id: event?.toolCallId,
        ...editFields(event?.input),
        ...sessionFields(context),
      });
    });

    pi.on("agent_end", (event, context) => {
      turn.end(event?.messages);
      if (endsAtAgentEnd && !event?.willContinue) {
        stoppedAtEnd = true;
        stop(context, abortedRun(event?.messages));
      }
    });

    pi.on("agent_settled", (event, context) => {
      if (stoppedAtEnd) {
        stoppedAtEnd = false;
        return;
      }
      stop(context, event?.aborted === true);
    });

    pi.on("model_select", (event, context) => {
      callHook("PostModelSwitch", {
        to_model: event?.model?.id ?? event?.model,
        ...sessionFields(context),
        ...usageFields(context),
      });
    });

    pi.on("ui_prompt_start", (event) => status.block(event?.kind, event?.title));

    pi.on("ui_prompt_end", () => status.unblock());

    pi.on("session_shutdown", (event, context) => {
      status.clear();
      return callHook("SessionEnd", { reason: event?.reason, ...sessionFields(context) });
    });
  };
}
