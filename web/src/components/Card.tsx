import { useCallback, useEffect, useRef, useState } from "react";
import { AnimatePresence, motion } from "motion/react";
import { ArrowUp, BookPlus, Check, Lightbulb, Loader2, Sparkle } from "lucide-react";
import { type CardData, send } from "@/bridge";
import {
  type ChatMsg,
  type ExamplePair,
  type FixDetail,
  type RewriteState,
  chatRefine,
  fetchExamples,
  refineSystem,
  useFixExplanations,
  useLanguage,
  useRewrite,
} from "@/useRewrite";
import {
  Tabs,
  TabsContent,
  TabsContents,
  TabsList,
  TabsTrigger,
} from "@/components/ui/motion-tabs";
import { Button } from "@/components/ui/button";
import { Kbd } from "@/components/ui/kbd";
import { Chip } from "@/components/ui/chip";
import { IconButton } from "@/components/ui/icon-button";
import { countChanges } from "@/lib/diff";
import { displayName } from "@/models/adapters";
import { keepsLinks } from "@/lib/links";
import { DiffText } from "./DiffText";
import { TextSkeleton } from "./TextSkeleton";

// Quick-filter edits shown as chips above the composer (Rephrase tab).
const CHIPS: { label: string; instruction: string }[] = [
  {
    label: "Shorten",
    instruction:
      "Make it noticeably shorter and more concise — cut filler words and tighten the phrasing.",
  },
  {
    label: "Expand",
    instruction:
      "Add a concrete detail or example so the text is clearly longer and more descriptive.",
  },
  {
    label: "More formal",
    instruction:
      "Rewrite in a formal, professional register; avoid contractions and casual phrasing.",
  },
  {
    label: "Confident",
    instruction:
      "Rewrite it assertively and confidently; remove hedging words like 'sometimes', 'maybe', and 'I think'.",
  },
];

// Tighter bottom: the footer below brings its own p-2, and stacking full
// padding on both sides left ~20px above Accept (the app's rhythm is 10-14px).
const CONTENT = "px-2 pt-3 pb-1";

// Which routing task serves each rewrite style.
/** A plain character with no modifier — the user carrying on with their own
 *  message rather than driving the card. Shortcuts (⌘, ⌃, ⌥) and named keys
 *  like Tab, Escape and the arrows are left to the card. */
function isTyping(e: KeyboardEvent): boolean {
  if (e.metaKey || e.ctrlKey || e.altKey) return false;
  if (e.key.length !== 1) return false;   // named keys are all longer
  const t = e.target;
  // Typing in the instruction box is for the card, not the field.
  return !(t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement);
}

const STYLE_TASK: Record<string, "grammar" | "compose" | "translate"> = {
  grammar: "grammar",
  rephrase: "compose",
  shorten: "compose",
  translate: "translate",
};

/** Chat URL for a style, honoring per-task model routing (older hosts only
 *  send the single llmUrl). */
function urlFor(card: CardData, style: string): string {
  return card.llmUrls?.[STYLE_TASK[style] ?? "compose"] ?? card.llmUrl;
}

/** Whether the model behind a style's task supports it. */
function styleSupported(card: CardData, style: string): boolean {
  return card.capabilities?.[STYLE_TASK[style] ?? "compose"] ?? true;
}

/** Friendly name of the model behind a task: catalog display name when the
 *  file is known, else the file name without its extension. */
function modelLabel(card: CardData, task: "grammar" | "compose" | "translate") {
  const file = card.llmModels?.[task];
  return file ? displayName(file) : null;
}

/** A chip icon that reveals the current view's model name on hover. The label
 *  is always laid out (opacity only), so nothing shifts. Use `flex-row-reverse`
 *  via className to put the icon on the left (footer placement). */
function ModelBadge({
  card,
  task,
  className,
}: {
  card: CardData;
  task: "grammar" | "compose" | "translate";
  className?: string;
}) {
  const label = modelLabel(card, task);
  if (!label) return null;
  return (
    <span
      className={`group flex flex-none items-center gap-1.5 px-1 ${className ?? ""}`}
    >
      <span className="text-[10px] text-muted-foreground/80 opacity-0 transition-opacity duration-150 group-hover:opacity-100">
        {label}
      </span>
      <Sparkle
        aria-label={`Model: ${label}`}
        className="size-3.5 text-muted-foreground/50 transition-colors group-hover:text-muted-foreground"
      />
    </span>
  );
}
const BODY = "min-h-[22px] pl-2";
const RESULT = "text-[15px] leading-[1.45] text-subtle";
const TAB_KBD =
  "-me-1 ms-0.5 border-white/20 text-[10px] text-primary-foreground group-hover:text-white";

export function CardContent({ card }: { card: CardData }) {
  return card.mode === "grammar" ? (
    <GrammarBody card={card} />
  ) : (
    <RewriteBody card={card} />
  );
}

function GrammarBody({ card }: { card: CardData }) {
  const canAccept = card.result.trim() !== card.original.trim() && !!card.result;

  // Friendly "why" for every change in the fix, from the local LLM (cached).
  const { fixes } = useFixExplanations(
    card.original,
    card.result,
    card.llmUrl,
    canAccept && card.ready && !!card.llmUrl && card.explainFixes &&
      (card.capabilities?.compose ?? true),
  );

  // Keyboard: Tab accepts the correction, Esc dismisses.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        send({ type: "dismiss" });
      } else if (e.key === "Tab" && canAccept) {
        e.preventDefault();
        send({ type: "applyRewrite", text: card.result });
      } else if (isTyping(e)) {
        e.preventDefault();
        send({ type: "typeThrough", text: e.key });
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [canAccept, card.result]);

  return (
    <>
      <div className={CONTENT}>
        <DiffText original={card.original} result={card.result} />
        {card.explainFixes && fixes && fixes.length > 0 && (
          <FixExplanations fixes={fixes} llmUrl={card.llmUrl} />
        )}
      </div>
      {/* Opened by hovering a squiggle, so it never holds the keyboard: Swift
          claims Tab while it is open. Ignore stops flagging this sentence. */}
      <div className="flex items-center justify-end gap-2 p-2">
        {card.addableWord && (
          <Button
            variant="ghost"
            onClick={() => send({ type: "addWord", word: card.addableWord ?? "" })}
            className="mr-auto min-w-0"
            title="Never flag this word again"
          >
            <BookPlus className="size-3.5" />
            <span className="truncate">Add to dictionary</span>
          </Button>
        )}
        <Button variant="default" onClick={() => send({ type: "dismiss" })}>
          Ignore
        </Button>
        <Button
          variant="brand"
          disabled={!canAccept}
          onClick={() => send({ type: "applyRewrite", text: card.result })}
        >
          Accept
          <Kbd variant="outline" className={TAB_KBD}>
            TAB
          </Kbd>
        </Button>
      </div>
    </>
  );
}

/** The card's tab-switching shortcut, inline in the footer beside Accept. */
function ShortcutHints({ visible }: { visible: boolean }) {
  const key =
    "inline-flex h-[18px] min-w-[18px] items-center justify-center rounded border border-border bg-white/[0.06] px-1 text-[11px] font-medium text-foreground/80 shadow-[0_1px_1px_rgba(0,0,0,0.35),inset_0_1px_0_rgba(255,255,255,0.08)]";
  return (
    <div
      className={`mr-auto flex items-center gap-1.5 text-[11px] text-muted-foreground transition-opacity duration-150 ${
        visible ? "opacity-100" : "opacity-0"
      }`}
      aria-hidden={!visible}
    >
      <kbd className={key}>⌘</kbd>
      <span className="text-muted-foreground/60">+</span>
      <kbd className={key}>←</kbd>
      <kbd className={key}>→</kbd>
      <span className="ml-0.5">Switch tabs</span>
    </div>
  );
}

/** The friendly "why" under a grammar fix — one row per change, so multi-fix
 *  corrections are fully covered, each with on-demand examples. */
function FixExplanations({
  fixes,
  llmUrl,
}: {
  fixes: FixDetail[];
  llmUrl: string;
}) {
  return (
    <div className="mt-2.5 ml-2 flex flex-col gap-2 rounded-md border border-border bg-white/[0.04] px-2.5 py-2 text-[12px] leading-relaxed">
      {fixes.map((f, i) => (
        <FixRow key={`${f.from}|${f.to}|${i}`} fix={f} llmUrl={llmUrl} />
      ))}
    </div>
  );
}

function FixRow({ fix, llmUrl }: { fix: FixDetail; llmUrl: string }) {
  // null = not requested yet; [] = requested but failed.
  const [examples, setExamples] = useState<ExamplePair[] | null>(null);
  const [loading, setLoading] = useState(false);

  const show = () => {
    if (loading || examples) return;
    setLoading(true);
    fetchExamples(fix, llmUrl).then((ex) => {
      setLoading(false);
      setExamples(ex ?? []);
    });
  };

  return (
    <div className="flex items-start gap-1.5">
      <Lightbulb className="mt-[3px] size-3.5 flex-none text-[#f7c948]" />
      <div className="min-w-0">
        {fix.from && (
          <span className="text-diff-del line-through">{fix.from}</span>
        )}
        {fix.from && fix.to && (
          <span className="mx-1 text-muted-foreground">→</span>
        )}
        {fix.to && <span className="text-diff-ins">{fix.to}</span>}
        <span className="mx-1.5 text-muted-foreground">·</span>
        <span className="font-medium text-foreground">{fix.rule}.</span>{" "}
        <span className="text-muted-foreground">{fix.explanation}</span>
        {examples == null && (
          <button
            onClick={show}
            disabled={loading}
            className="ml-1.5 inline-flex cursor-pointer items-center gap-1 text-[#6eb1f7] underline-offset-2 hover:underline disabled:cursor-default disabled:opacity-70"
          >
            {loading && <Loader2 className="size-3 animate-spin" />}
            {loading ? "Loading…" : "See examples"}
          </button>
        )}
        {examples && examples.length > 0 && (
          <ul className="mt-1.5 flex flex-col gap-1">
            {examples.map((e, i) => (
              <li key={i}>
                <span className="text-diff-del line-through">{e.wrong}</span>
                <span className="mx-1.5 text-muted-foreground">→</span>
                <span className="text-diff-ins">{e.right}</span>
              </li>
            ))}
          </ul>
        )}
        {examples && examples.length === 0 && (
          <span className="ml-1.5 text-muted-foreground italic">
            Couldn't load examples.
          </span>
        )}
      </div>
    </div>
  );
}

function RewriteBody({ card }: { card: CardData }) {
  const [active, setActive] = useState(card.styles[0]?.id ?? "grammar");
  const [results, setResults] = useState<Record<string, RewriteState>>({});
  // Retry ("try again" variations) was removed from the UI; attempts stays 0.
  const [attempts] = useState<Record<string, number>>({});
  const [refined, setRefined] = useState<Record<string, string>>({});
  // Per-style refine conversation so custom prompts accumulate; retry replays.
  const [chats, setChats] = useState<Record<string, ChatMsg[]>>({});
  const [refiningStyle, setRefiningStyle] = useState<string | null>(null);
  const [feedback, setFeedback] = useState("");
  const [activeChip, setActiveChip] = useState<string | null>(null);
  const [tabsHovered, setTabsHovered] = useState(false);
  const onResult = useCallback(
    (id: string, s: RewriteState) => setResults((p) => ({ ...p, [id]: s })),
    [],
  );

  const visibleStyles = card.styles;
  const visibleIds = visibleStyles.map((s) => s.id).join("|");
  const current = active;

  // Detect the language so Rephrase replies in it (waits for it); Grammar/
  // Translate don't need it.
  const { loading: langLoading, lang: language } = useLanguage(
    card.original,
    card.llmUrl,
    card.ready,
  );
  const needsLang = (id: string) => id === "rephrase";

  const cycle = useCallback(
    (dir: 1 | -1) => {
      const ids = visibleIds.split("|");
      if (ids.length < 2) return;
      setActive((cur) => {
        const i = Math.max(0, ids.indexOf(cur));
        return ids[(i + dir + ids.length) % ids.length];
      });
    },
    [visibleIds],
  );

  // ⌘←/⌘→ cycle the tabs. A plain ←/→ isn't ours — it's the user moving the
  // caret in the field they were writing in, so pass it through (closes the
  // card, like typing does). Inputs handle their own arrows.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const t = e.target;
      if (t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement)
        return;
      if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
      e.preventDefault();
      if (e.metaKey) {
        cycle(e.key === "ArrowLeft" ? -1 : 1);
      } else {
        send({ type: "passThroughKey", key: e.key, shift: e.shiftKey });
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [cycle]);

  // Tab switches animate the content height, so anything pinned below it
  // (chips + the Accept footer) swims with the spring. Blur + fade that zone
  // out for the switch and bring it back once the height has settled.
  const [switching, setSwitching] = useState(false);
  const firstTab = useRef(true);
  useEffect(() => {
    if (firstTab.current) {
      firstTab.current = false;
      return;
    }
    setSwitching(true);
    const t = setTimeout(() => setSwitching(false), 340);
    return () => clearTimeout(t);
  }, [current]);

  const activeRes = results[current];
  const refining = refiningStyle === current;
  const activeText = refined[current] ?? activeRes?.text ?? "";
  // Typing back a rewrite that dropped or reworded a link would destroy it.
  const breaksLink =
    !refining && activeText !== "" && !keepsLinks(activeText, card.links ?? []);
  const canAccept =
    !refining &&
    !breaksLink &&
    (refined[current] != null ||
      (!!activeRes && !activeRes.loading && !activeRes.error)) &&
    activeText !== "" &&
    activeText.trim() !== card.original.trim();

  const sendRefine = useCallback(
    (style: string, convo: ChatMsg[]) => {
      setRefiningStyle(style);
      const full: ChatMsg[] = [
        { role: "system", content: refineSystem(language, card.links) },
        ...convo,
      ];
      chatRefine(full, card.llmUrl).then((out) => {
        setRefiningStyle((s) => (s === style ? null : s));
        if (!out) return;
        setChats((p) => ({
          ...p,
          [style]: [...convo, { role: "assistant", content: out }],
        }));
        setRefined((p) => ({ ...p, [style]: out }));
      });
    },
    [card.llmUrl, card.links, language],
  );

  // `reset` (chips) starts a fresh conversation from the original; otherwise it
  // continues the existing one (custom prompts accumulate).
  const runInstruction = useCallback(
    (instruction: string, base: string | undefined, reset: boolean) => {
      if (!instruction.trim() || refiningStyle) return;
      const style = current;
      const prior = reset ? [] : (chats[style] ?? []);
      const userMsg: ChatMsg =
        prior.length === 0
          ? {
              role: "user",
              content: `Here is the text:\n${base ?? ""}\n\nInstruction: ${instruction}`,
            }
          : { role: "user", content: instruction };
      if (prior.length === 0 && !base) return;
      sendRefine(style, [...prior, userMsg]);
    },
    [refiningStyle, current, chats, sendRefine],
  );

  const submitFeedback = useCallback(() => {
    const instruction = feedback.trim();
    if (!instruction) return;
    setFeedback("");
    setActiveChip(null);
    runInstruction(instruction, refined[current] ?? activeRes?.text, false);
  }, [feedback, runInstruction, refined, activeRes, current]);

  // Tab accepts, Esc dismisses (ignored while the composer is focused).
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const t = e.target;
      if (t instanceof HTMLInputElement || t instanceof HTMLTextAreaElement)
        return;
      if (e.key === "Escape") {
        e.preventDefault();
        send({ type: "dismiss" });
      } else if (e.key === "Tab" && canAccept) {
        e.preventDefault();
        send({ type: "applyRewrite", text: activeText });
      } else if (isTyping(e)) {
        e.preventDefault();
        send({ type: "typeThrough", text: e.key });
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [canAccept, activeText]);

  if (!card.ready) {
    return (
      <>
        <div className={CONTENT}>
          <div className={`${RESULT} text-muted-foreground italic`}>
            Model still loading…
          </div>
        </div>
        <div className="flex items-center justify-end gap-2 p-2">
          <Button variant="brand" disabled>
            Accept
            <Kbd variant="outline" className={TAB_KBD}>
              TAB
            </Kbd>
          </Button>
        </div>
      </>
    );
  }

  return (
    <>
      <Tabs value={current} onValueChange={setActive} className="gap-0">
        <div className="flex items-center justify-between gap-2 border-b border-border p-2">
          <TabsList
            className="h-7 bg-transparent p-0"
            activeClassName="bg-accent shadow-none ring-1 ring-border"
            onMouseEnter={() => setTabsHovered(true)}
            onMouseLeave={() => setTabsHovered(false)}
          >
            {visibleStyles.map((s) => {
              const r = results[s.id];
              const ready = !!r && !r.loading && !r.error;
              const unchanged = ready && r.text.trim() === card.original.trim();
              const ok = s.id === "grammar" && unchanged;
              const errors =
                s.id === "grammar" && ready && !unchanged
                  ? countChanges(card.original, r.text)
                  : 0;
              return (
                <TabsTrigger
                  key={s.id}
                  value={s.id}
                  className="gap-1 px-2.5 text-xs text-muted-foreground transition-colors hover:text-foreground"
                >
                  {s.label}
                  {ok && (
                    <Check
                      className="size-3 text-diff-ins"
                      strokeWidth={3}
                    />
                  )}
                  {errors > 0 && (
                    <span className="inline-flex h-[15px] min-w-[15px] items-center justify-center rounded-full bg-destructive px-1 text-[10px] leading-none font-semibold text-white tabular-nums">
                      {errors > 9 ? "9+" : errors}
                    </span>
                  )}
                </TabsTrigger>
              );
            })}
          </TabsList>
          <ModelBadge card={card} task={STYLE_TASK[current] ?? "compose"} />
        </div>
        <div className={CONTENT}>
          <TabsContents>
            {visibleStyles.map((s) => (
              <TabsContent key={s.id} value={s.id}>
                <RewritePanel
                  style={s.id}
                  original={card.original}
                  llmUrl={urlFor(card, s.id)}
                  modelFile={card.llmModels?.[STYLE_TASK[s.id] ?? "compose"]}
                  explainUrl={card.llmUrl}
                  explain={card.explainFixes && (card.capabilities?.compose ?? true)}
                  supported={styleSupported(card, s.id)}
                  precomputed={
                    s.id === "grammar" ? card.grammarResult : undefined
                  }
                  enabled={
                    s.id === current &&
                    (!needsLang(s.id) || !langLoading) &&
                    !(s.id === "grammar" && card.grammarResult != null)
                  }
                  language={language}
                  attempt={attempts[s.id] ?? 0}
                  target={card.targetLanguage}
                  links={card.links}
                  override={refined[s.id]}
                  refining={refiningStyle === s.id}
                  onResult={onResult}
                />
              </TabsContent>
            ))}
          </TabsContents>
        </div>
      </Tabs>

      {/* Same treatment the tab panels get during a switch (blur + fade on the
          same spring), so the footer reads as part of one transition. */}
      <motion.div
        className={switching ? "pointer-events-none" : undefined}
        animate={
          switching
            ? { opacity: 0, filter: "blur(3px)" }
            : { opacity: 1, filter: "blur(0px)" }
        }
        transition={{ type: "spring", stiffness: 300, damping: 30, bounce: 0 }}
      >
      {/* The chips only exist on Rephrase — animate their height with the same
          spring as the tab content, so the card's bottom edge moves as one
          glide instead of stepping when they mount/unmount. */}
      <AnimatePresence initial={false}>
        {current === "rephrase" && (
          <motion.div
            key="chips"
            className="overflow-hidden"
            initial={{ height: 0, opacity: 0 }}
            animate={{ height: "auto", opacity: 1 }}
            exit={{ height: 0, opacity: 0 }}
            transition={{ type: "spring", stiffness: 260, damping: 30, bounce: 0 }}
          >
            <div className="flex flex-wrap gap-1.5 pt-2.5 pr-2 pb-0 pl-3">
              {CHIPS.map((c) => (
                <Chip
                  key={c.label}
                  active={activeChip === c.label}
                  disabled={refining}
                  onClick={() => {
                    setActiveChip(c.label);
                    runInstruction(c.instruction, card.original, true);
                  }}
                >
                  {c.label}
                </Chip>
              ))}
            </div>
          </motion.div>
        )}
      </AnimatePresence>

      <div className="flex items-center justify-end gap-2 p-2">
        {current !== "rephrase" && visibleStyles.length > 1 && (
          <ShortcutHints visible={tabsHovered} />
        )}
        {current === "rephrase" && (
          <>
            <input
              className="ml-2 min-w-0 flex-1 border-none bg-transparent p-0 text-[13px] text-foreground outline-none placeholder:text-muted-foreground"
              placeholder="Tell the model what to change…"
              value={feedback}
              disabled={refining}
              onChange={(e) => setFeedback(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter") {
                  e.preventDefault();
                  submitFeedback();
                } else if (
                  (e.key === "ArrowLeft" || e.key === "ArrowRight") &&
                  e.metaKey
                ) {
                  // ⌘←/⌘→ switches tabs; a plain arrow moves the caret within
                  // the instruction box (default input behaviour).
                  e.preventDefault();
                  cycle(e.key === "ArrowLeft" ? -1 : 1);
                } else if (e.key === "Tab" && canAccept) {
                  // The composer is autofocused, and the window-level handler
                  // skips events aimed at inputs — without this, the first Tab
                  // only moves focus out of the composer and it takes a second
                  // one to accept.
                  e.preventDefault();
                  send({ type: "applyRewrite", text: activeText });
                }
              }}
            />
            <IconButton
              aria-label="Send feedback"
              disabled={refining || !feedback.trim()}
              onClick={submitFeedback}
            >
              {refining ? (
                <Loader2 className="size-3.5 animate-spin" />
              ) : (
                <ArrowUp className="size-3.5" />
              )}
            </IconButton>
          </>
        )}
        {breaksLink && (
          <span className="text-[11px] text-muted-foreground">
            This would remove your link
          </span>
        )}
        <Button
          variant="brand"
          disabled={!canAccept}
          onClick={() => send({ type: "applyRewrite", text: activeText })}
        >
          Accept
          <Kbd variant="outline" className={TAB_KBD}>
            TAB
          </Kbd>
        </Button>
      </div>
      </motion.div>
    </>
  );
}

/** Shown when the tab's backing model lacks the capability (e.g. a grammar-only
 *  fine-tune asked to rephrase): explain and route to Settings. */
function UnsupportedPanel({ style }: { style: string }) {
  const what =
    style === "translate" ? "translate" : "rewrite text";
  return (
    <div className={BODY}>
      <div className="flex flex-col items-start gap-2 py-1">
        <span className="text-[13px] text-muted-foreground">
          The current model is built for grammar fixes only — it can't {what}.
          Pick a different model for this task in Settings.
        </span>
        <Button size="sm" variant="default" onClick={() => send({ type: "openSettings" })}>
          Open Settings
        </Button>
      </div>
    </div>
  );
}

function RewritePanel({
  style,
  original,
  llmUrl,
  modelFile,
  explainUrl,
  explain,
  supported,
  precomputed,
  enabled,
  language,
  attempt,
  target,
  override,
  refining,
  links,
  onResult,
}: {
  style: string;
  original: string;
  llmUrl: string;
  /** Backing model's file (adapter lookup for output validation). */
  modelFile?: string;
  /** Compose-model URL for explainers (may differ from the tab's own URL). */
  explainUrl: string;
  explain: boolean;
  supported: boolean;
  /** Ready-made result (Harper grammar) — rendered instead of fetching. */
  precomputed?: string;
  enabled: boolean;
  language: string | null;
  attempt: number;
  target: string;
  override?: string;
  refining?: boolean;
  /** Link titles the rewrite must keep verbatim. */
  links?: string[];
  onResult: (id: string, s: RewriteState) => void;
}) {
  const fetched = useRewrite(
    style, original, llmUrl, enabled && supported, language, attempt, target,
    modelFile, links);
  const st: RewriteState =
    precomputed != null
      ? { loading: false, text: precomputed, error: false }
      : fetched;
  useEffect(() => {
    onResult(style, st);
  }, [style, st.loading, st.text, st.error, onResult]);

  // Grammar tab: explain each change (same explainers as the squiggle card).
  const isGrammar = style === "grammar";
  const corrected = !st.loading && !st.error && st.text.trim() !== original.trim();
  const { fixes } = useFixExplanations(
    original,
    st.text,
    explainUrl,
    isGrammar && explain && corrected && override == null,
  );

  if (!supported) return <UnsupportedPanel style={style} />;
  if (refining)
    return (
      <div className={BODY}>
        <TextSkeleton text={override ?? st.text ?? original} />
      </div>
    );
  if (override != null)
    return (
      <div className={BODY}>
        {style === "translate" ? (
          <div className={RESULT}>{override}</div>
        ) : (
          <DiffText original={original} result={override} />
        )}
      </div>
    );
  if (st.loading)
    return (
      <div className={BODY}>
        <TextSkeleton text={original} />
      </div>
    );
  if (st.error)
    return (
      <div className={BODY}>
        <div className={`${RESULT} text-muted-foreground italic`}>
          Couldn't reach the model.
        </div>
      </div>
    );
  if (style === "translate")
    return (
      <div className={BODY}>
        {st.text.trim() === original.trim() ? (
          <div className="text-[14px] text-diff-ins">
            ✓ Already in {target} — nothing to translate.
          </div>
        ) : (
          <div className={RESULT}>{st.text}</div>
        )}
      </div>
    );
  if (st.text.trim() === original.trim())
    return (
      <div className={BODY}>
        <div className="text-[14px] text-diff-ins">
          ✓ Looks good — no changes needed.
        </div>
      </div>
    );
  return (
    <div className={BODY}>
      <DiffText original={original} result={st.text} />
      {isGrammar && explain && fixes && fixes.length > 0 && (
        <FixExplanations fixes={fixes} llmUrl={explainUrl} />
      )}
    </div>
  );
}
