// How to make the serving model answer in JSON.
//
// General models take a JSON schema (`response_format`). Our Gemma fine-tunes
// were trained to answer with the JSON straight away, and llama.cpp's Gemma 4
// chat format doesn't allow an answer to start with `{"` under a schema: the
// model is pushed into a "thinking" text and the answer comes back empty. They
// get the same shape as a plain GBNF grammar, with the prompt they were trained
// on (it carries Gemma's thinking marker). Mirrors `correctGrammar` in LLM.swift.

import { adapterFor } from "@/models/adapters";

type Schema = {
  type: string;
  properties?: Record<string, Schema>;
  items?: Schema;
  minItems?: number;
  maxItems?: number;
};

export type JsonFormat = { type: string; json_schema: { schema: Schema } };

const STRING_RULES =
  'string ::= "\\"" char* "\\""\n' +
  'char ::= [^"\\\\\\x7F\\x00-\\x1F] | "\\\\" (["\\\\/bfnrt] | "u" [0-9a-fA-F]{4})';

/** GBNF for the schemas the card uses: objects, strings and arrays. */
export function gbnf(schema: Schema): string {
  const rule = (s: Schema): string => {
    if (s.type === "string") return "string";
    if (s.type === "array") {
      const item = rule(s.items!);
      const min = Math.max(1, s.minItems ?? 1);
      const max = s.maxItems ?? "";
      return `"[" ${item} (", " ${item}){${min - 1},${max === "" ? "" : max - 1}} "]"`;
    }
    const fields = Object.entries(s.properties ?? {}).map(
      ([name, value], i) => `"${i ? ", " : ""}\\"${name}\\": " ${rule(value)}`,
    );
    return `"{" ${fields.join(" ")} "}"`;
  };
  return `root ::= ${rule(schema)}\n${STRING_RULES}`;
}

const isFineTune = (file: string) =>
  !!adapterFor(file)?.grammarPrompt || file.startsWith("nib-grammar");

// Chat URL → whether a fine-tune answers there. Switching models restarts the
// server on the same port, so this is only remembered briefly.
const served = new Map<string, { fineTune: boolean; at: number }>();
const REMEMBER_MS = 5_000;

async function servesFineTune(llmUrl: string): Promise<boolean> {
  const known = served.get(llmUrl);
  if (known && Date.now() - known.at < REMEMBER_MS) return known.fineTune;
  try {
    const res = await fetch(new URL("/props", llmUrl), {
      signal: AbortSignal.timeout(2_000),
    });
    if (!res.ok) return false;
    const path = String((await res.json())?.model_path ?? "");
    const fineTune = isFineTune(path.split("/").pop() ?? "");
    served.set(llmUrl, { fineTune, at: Date.now() });
    return fineTune;
  } catch {
    return false; // not up yet: the chat request fails too and is retried
  }
}

/** The request fields that make the model at `llmUrl` answer in `format`. */
export async function answerFormat(llmUrl: string, format: JsonFormat) {
  return (await servesFineTune(llmUrl))
    ? {
        grammar: gbnf(format.json_schema.schema),
        chat_template_kwargs: { enable_thinking: true },
      }
    : { response_format: format };
}
