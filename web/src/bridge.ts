// The contract between the React UI and the Swift host (WKWebView).
//
//  Swift → JS : window.loco.setCard(data) / window.loco.setSettings(state)
//  JS → Swift : window.webkit.messageHandlers.loco.postMessage({...})
//
// The same bundle drives two surfaces, picked by URL hash: the card (default)
// and the settings window (#settings).

export interface RewriteStyleOption {
  id: string;
  label: string;
}

/** Card data pushed from Swift. Grammar carries a precomputed `result`; rewrite
 *  carries `styles` + `llmUrl` and React fetches each style from the LLM. */
/** Per-task chat URLs (grammar / compose / translate may be different models). */
export interface TaskUrls {
  grammar: string;
  compose: string;
  translate: string;
}

/** Whether the model backing each task actually supports it. */
export interface TaskCapabilities {
  grammar: boolean;
  compose: boolean;
  translate: boolean;
}

export interface CardData {
  mode: "grammar" | "rewrite";
  /** The text the accepted result will replace. */
  original: string;
  /** Grammar only: the corrected sentence. */
  result: string;
  /** Rewrite card: precomputed grammar correction (Harper, English) — the
   *  Grammar tab renders this instantly instead of fetching the LLM. */
  grammarResult?: string;
  /** Rewrite only: the style tabs. */
  styles: RewriteStyleOption[];
  /** Compose-model chat URL (refine/explainers/language detection). */
  llmUrl: string;
  /** Per-task chat URLs; falls back to `llmUrl` when absent (older hosts). */
  llmUrls?: TaskUrls;
  /** Model file name backing each task (for the card's footer label). */
  llmModels?: TaskUrls;
  /** Per-task capability of the backing models; assumed true when absent. */
  capabilities?: TaskCapabilities;
  /** Whether the local model is ready. */
  ready: boolean;
  /** Target language for the Translate tab (default "English"). */
  targetLanguage: string;
  /** Whether to show the per-change rule explainers under grammar fixes. */
  explainFixes: boolean;
  /** Titles of the links inside `original`, in order (Slack's inline links). */
  links?: string[];
  /** Grammar card: the one word the fix changes, offered for the dictionary. */
  addableWord?: string | null;
}

export interface SettingsState {
  enabled: boolean;
  accessibilityTrusted: boolean;
  /** Local LLM status, e.g. "Loading model…", "Ready", "Error: …". */
  llmStatus: string;
  /** The loaded GGUF model's filename. */
  model: string;
  /** Default target language for translations. */
  targetLanguage: string;
  /** Whether first-run onboarding has been completed (drives which view shows). */
  onboardingCompleted: boolean;
  /** Whether to show the per-change rule explainers under grammar fixes. */
  explainFixes: boolean;
  showAcceptHint: boolean;
  /** Apps the user has switched Nib off for (menu-bar icon → right-click). */
  blockedApps: { id: string; name: string }[];
  /** The app the user was last working in — offered for a one-tap switch off. */
  currentApp?: { id: string; name: string };
  /** Catalog model ids already downloaded to the models dir. */
  downloadedModels: string[];
  /** User-supplied .gguf file names in the models dir (non-catalog). */
  customModels: string[];
  /** App version ("dev" for unbundled dev builds). */
  version: string;
  /** Catalog model id assigned per task ("default" = the active model). */
  taskModels: { grammar: string; compose: string; translate: string };
  /** The personal dictionary: words never flagged. */
  knownWords: string[];
  /** The open-card shortcut, as a display string (e.g. "⌘`"). */
  hotkey: string;
}

type OutboundMessage =
  | { type: "ready" }
  | { type: "applyRewrite"; text: string }
  | { type: "dismiss" }
  // The user typed a printable character while the card was open: close it and
  // put that character in the field they were writing in.
  | { type: "typeThrough"; text: string }
  // A plain ←/→ while the card is open: close it and move the caret in the
  // field. `shift` preserves selection-extending.
  | { type: "passThroughKey"; key: "ArrowLeft" | "ArrowRight"; shift: boolean }
  | { type: "resize"; width: number; height: number }
  /** Frame-time report for one morph animation phase (perf diagnosis). */
  | {
      type: "morphPerf";
      phase: string;
      frames: number;
      worstMs: number;
      avgMs: number;
      droppedPct: number;
      renders: number;
      totalMs: number;
    }
  | { type: "setEnabled"; value: boolean }
  | { type: "setTargetLanguage"; value: string }
  // Rebind the open-card shortcut. `code` is a JS KeyboardEvent.code.
  | {
      type: "setHotkey";
      code: string;
      cmd: boolean;
      shift: boolean;
      option: boolean;
      control: boolean;
    }
  // Free / restore the global hotkey while the shortcut recorder is open.
  | { type: "beginHotkeyRecording" }
  | { type: "endHotkeyRecording" }
  | { type: "setExplainFixes"; value: boolean }
  | { type: "setShowAcceptHint"; value: boolean }
  | { type: "unblockApp"; id: string }
  // Ask for the installed-app list; it arrives via setApps.
  | { type: "listApps" }
  | { type: "setAppBlocked"; id: string; name: string; blocked: boolean }
  | { type: "openAccessibility" }
  | { type: "chooseModel" }
  // Download a catalog model from Hugging Face (id from the curated list).
  | { type: "downloadModel"; id: string }
  // Activate a catalog model that's already on disk (no download).
  | { type: "selectModel"; id: string }
  // Pin a task (grammar/compose/translate) to a catalog model id, a
  // user-supplied file ("file:<name>.gguf"), or "default".
  | { type: "setTaskModel"; task: "grammar" | "compose" | "translate"; id: string }
  // Open the models folder in Finder (drop .gguf files there to use them).
  | { type: "openModelsFolder" }
  // From the card: a capability disclaimer's button — close card, open settings.
  | { type: "openSettings" }
  | { type: "cancelDownload" }
  | { type: "closeSettings" }
  // Mousedown on the card's top bar — Swift starts a native window drag.
  | { type: "dragWindow" }
  // Ask Swift to hit the GitHub releases API; result arrives via updateStatus.
  | { type: "checkForUpdates" }
  // Download + install a release in place, then relaunch (progress arrives via
  // downloadProgress with id "app-update"). Dev builds open the release page.
  | { type: "installUpdate"; version: string; url: string }
  // Open an https link in the default browser.
  | { type: "openURL"; url: string }
  // Open the llama-server log file (debugging model issues).
  | { type: "openLogs" }
  // Onboarding sandbox: while active, ⌘` targets the onboarding's own textarea
  // so the user can try the real card without leaving the flow. `sandboxRephrase`
  // is the hover-the-pill equivalent of pressing ⌘`; `sandboxGrammar` opens the
  // grammar card for a flagged word at the given DOM rect.
  | { type: "sandbox"; active: boolean }
  | { type: "sandboxRephrase" }
  | {
      type: "sandboxGrammar";
      original: string;
      corrected: string;
      x: number;
      y: number;
      w: number;
      h: number;
    }
  // Reopen the app whose accessibility is wedged; dismiss the alert.
  | { type: "reopenApp" }
  | { type: "dismissAlert" }
  | { type: "addWord"; word: string }
  | { type: "addKnownWord"; word: string }
  | { type: "removeKnownWord"; word: string }
  | { type: "quit" };

interface WebkitBridge {
  messageHandlers?: {
    loco?: { postMessage: (msg: OutboundMessage) => void };
  };
}

/** An installed app, for the per-app on/off screen. */
export interface AppInfo {
  id: string;
  name: string;
  /** 32pt icon as a data: URI, absent if it couldn't be read. */
  icon?: string;
}

/** Progress of an in-flight catalog-model download, pushed from Swift. */
export interface DownloadProgress {
  id: string;
  /** 0–1. */
  progress: number;
  done: boolean;
  error?: string;
}

/** The wedged-app alert's data, pushed from Swift. */
export interface AlertData {
  /** The app whose accessibility server isn't responding. */
  appName: string;
}

/** The selection pill's state, pushed from Swift. */
export interface PillStatus {
  /** `idle` = ready but nothing running: the orb holds still. */
  state: "plain" | "idle" | "loading" | "open";
}

/** A rect in the merged surface's top-left CSS space (desktop-local pixels). */
export interface MorphRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** The unified overlay state, pushed from Swift to the Morph surface: where the
 *  pill sits and, when open, the card — so the pill can morph into the card. */
export interface MorphState {
  pill: {
    visible: boolean;
    state: PillStatus["state"];
    rect: MorphRect | null;
  };
  card: {
    data: CardData | null;
    rect: MorphRect | null;
    /** What the card grows out of when it isn't the pill (a hovered squiggle). */
    origin?: MorphRect | null;
  };
}

/** Result of an update check, pushed from Swift. */
export interface UpdateStatus {
  /** The running version. */
  current: string;
  /** Latest released version, absent if the check failed. */
  latest?: string;
  /** Release page to open when an update is available. */
  url: string;
}

interface LocoInbound {
  /** Swift → JS: pointer position over the overlay (page coords), or nulls
   *  when it left — drives hover in the never-key overlay panel. */
  pointer?: (x: number | null, y: number | null) => void;
  setCard?: (data: CardData) => void;
  setSettings?: (state: SettingsState) => void;
  /** Swift → JS: a sandbox rephrase/grammar fix was applied (the accepted text). */
  sandboxApplied?: (text: string) => void;
  /** Swift → JS: model download progress. */
  downloadProgress?: (d: DownloadProgress) => void;
  /** Swift → JS: update check result. */
  updateStatus?: (s: UpdateStatus) => void;
  /** Swift → JS: selection pill state (pill surface only). */
  setPill?: (s: PillStatus) => void;
  /** Swift → JS: unified overlay state (morph surface only). */
  setMorph?: (s: MorphState) => void;
  // Note: morphPerf below is JS → Swift (outbound), not an inbound handler.
  /** Swift → JS: wedged-app alert data (alert surface only). */
  setAlert?: (d: AlertData) => void;
  /** Swift → JS: the installed-app list (answer to listApps). */
  setApps?: (apps: AppInfo[]) => void;
}

declare global {
  interface Window {
    webkit?: WebkitBridge;
    loco?: LocoInbound;
  }
}

/** Send a message to the Swift host (no-op in a plain browser). */
export function send(msg: OutboundMessage): void {
  window.webkit?.messageHandlers?.loco?.postMessage(msg);
}

/** Register the inbound entry point Swift calls to push card data. */
export function onSetCard(handler: (data: CardData) => void): void {
  window.loco = { ...window.loco, setCard: handler };
}

/** Register the inbound entry point Swift calls to push settings state. */
export function onSetSettings(handler: (state: SettingsState) => void): void {
  window.loco = { ...window.loco, setSettings: handler };
}

/** Register the callback Swift invokes after a sandbox fix is applied. */
export function onSandboxApplied(handler: (text: string) => void): void {
  window.loco = { ...window.loco, sandboxApplied: handler };
}

/** Register a callback for download progress (models and app updates share the
 *  channel — filter by `id`). Multiple subscribers supported; returns an
 *  unsubscribe function. */
const downloadHandlers = new Set<(d: DownloadProgress) => void>();
export function onDownloadProgress(
  handler: (d: DownloadProgress) => void,
): () => void {
  downloadHandlers.add(handler);
  window.loco = {
    ...window.loco,
    downloadProgress: (d) => downloadHandlers.forEach((h) => h(d)),
  };
  return () => downloadHandlers.delete(handler);
}

/** Register the callback Swift invokes with an update check's result. */
export function onUpdateStatus(handler: (s: UpdateStatus) => void): void {
  window.loco = { ...window.loco, updateStatus: handler };
}

/** Register the callback Swift invokes with the installed-app list. */
export function onSetApps(handler: (apps: AppInfo[]) => void): void {
  window.loco = { ...window.loco, setApps: handler };
}

/** Register the callback Swift invokes with the pill's state. */
export function onSetPill(handler: (s: PillStatus) => void): void {
  window.loco = { ...window.loco, setPill: handler };
}

/** Register the callback Swift invokes with the wedged-app alert data. */
export function onSetAlert(handler: (d: AlertData) => void): void {
  window.loco = { ...window.loco, setAlert: handler };
}

/** Register the callback Swift invokes with the unified overlay (morph) state. */
export function onSetMorph(handler: (s: MorphState) => void): void {
  window.loco = { ...window.loco, setMorph: handler };
}
