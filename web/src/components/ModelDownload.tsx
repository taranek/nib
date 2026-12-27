import { useEffect, useState } from "react";
import { type DownloadProgress, onDownloadProgress, send } from "@/bridge";
import { Button } from "@/components/ui/button";
import { ADAPTERS } from "@/models/adapters";

/** The model Nib runs. */
export const MODEL = ADAPTERS[0];

/** Shown while the model isn't on this Mac yet: its download, or a button to
 *  start one. */
export function ModelDownload() {
  const [dl, setDl] = useState<DownloadProgress | null>(null);
  useEffect(
    () =>
      onDownloadProgress((d) => {
        if (d.id === MODEL.id) setDl(d);
      }),
    [],
  );
  const running = !!dl && !dl.error && !dl.done;
  const percent = Math.round((dl?.progress ?? 0) * 100);
  return (
    <div className="flex items-center justify-between gap-3">
      <div className="flex min-w-0 flex-col gap-0.5">
        <span className="text-[13px] text-foreground">
          {MODEL.display.name}
        </span>
        <span
          className={`text-[11px] ${dl?.error ? "text-diff-del" : "text-muted-foreground"}`}
        >
          {dl?.error ?? MODEL.display.size}
        </span>
      </div>
      {running ? (
        <div className="flex flex-none items-center gap-2">
          <span className="text-[11px] text-muted-foreground tabular-nums">
            {percent}%
          </span>
          <Button
            size="sm"
            variant="default"
            onClick={() => {
              send({ type: "cancelDownload" });
              setDl(null);
            }}
          >
            Cancel
          </Button>
        </div>
      ) : (
        <Button
          size="sm"
          variant="default"
          onClick={() => send({ type: "downloadModel", id: MODEL.id })}
        >
          {dl?.error ? "Try again" : "Download"}
        </Button>
      )}
    </div>
  );
}
