"use client";

import { useEffect, useId, useRef, useState, type CSSProperties, type KeyboardEvent, type ReactNode } from "react";
import { shelfCells } from "./story/shelf-motion";
import { tileText } from "./story/tile-glyphs";
import { clipboardItems } from "./story/clipboard-motion";
import { launcherResults } from "./launcher-commands";
import "./launcher.css";

export type LauncherTarget = { progress: number; section: string };

const icon = (paths: ReactNode) => <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">{paths}</svg>;

const icons: Record<string, ReactNode> = {
  clipboard: icon(<><rect x="6" y="5" width="13" height="16" rx="2" /><path d="M9 5V4a1 1 0 0 1 1-1h5a1 1 0 0 1 1 1v1M9.5 10h6M9.5 13.5h6M9.5 17h3.5" /></>),
  convert: icon(<><rect x="3.5" y="3.5" width="17" height="17" rx="3" /><circle cx="9" cy="9" r="1.8" /><path d="m20.5 15-5-5-11 10.5" /></>),
  calculator: icon(<><rect x="5" y="3" width="14" height="18" rx="2.5" /><path d="M8.5 7h7M8.5 11.5h.01M12 11.5h.01M15.5 11.5h.01M8.5 15h.01M12 15h.01M15.5 15v2.5M8.5 18h.01M12 18h.01" /></>),
  translation: icon(<><path d="M4 5h9M8.5 3v2M6 5c.6 3.4 2.8 6 6 7.5M11 5c-.8 3.8-3.4 6.8-7 8.5" /><path d="m12 21 4.5-10 4.5 10M13.6 17.5h5.8" /></>),
  snippets: icon(<path d="M8 7 3.5 12 8 17M16 7l4.5 5-4.5 5M13.5 5l-3 14" />),
  ai: icon(<><path d="M12 3.5 13.8 9l5.7 1.8-5.7 1.9L12 18.5l-1.8-5.8-5.7-1.9L10.2 9z" /><path d="M18.5 3v3M17 4.5h3" /></>),
  video: icon(<path d="M12 4v11M7.5 10.5 12 15l4.5-4.5M5 19.5h14" />),
  developer: icon(<path d="m7 8-4 4 4 4M17 8l4 4-4 4" />),
  link: icon(<path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1" />),
};

const image = shelfCells.filter((cell) => cell.kind === "image");
const imageSize = { columns: Math.max(...image.map((cell) => cell.column)) + 1, rows: Math.max(...image.map((cell) => cell.row)) + 1 };

export function toolIcon(id: string) {
  return icons[id];
}

export function Key({ children }: { children: ReactNode }) {
  return <kbd className="launcher-key">{children}</kbd>;
}

export function Tiles({ text }: { text: string }) {
  const glyph = tileText(text);
  const left = Math.min(...glyph.points.map((point) => point.x)), top = Math.min(...glyph.points.map((point) => point.y));
  const rows = Math.max(...glyph.points.map((point) => point.y)) - top + 1;
  return (
    <div className="launcher-tiles" role="img" aria-label={text} style={{ "--columns": glyph.width, "--rows": rows } as CSSProperties}>
      {glyph.points.map((point) => <i key={`${point.x}:${point.y}`} style={{ "--x": point.x - left, "--y": point.y - top } as CSSProperties} />)}
    </div>
  );
}

function Preview({ id, expression, answer }: { id: string; expression: string; answer: string | null }) {
  if (id === "calculator") return (
    <div className="launcher-preview-calc">
      <p className="launcher-preview-label">{(answer === null ? "24*18" : expression).replace(/\*/g, " × ")}</p>
      {answer && (answer.length > 7 || answer.includes("e")) ? <strong>{answer}</strong> : <Tiles text={answer ?? "432"} />}
    </div>
  );
  if (id === "clipboard") return (
    <ul className="launcher-clips">
      {[clipboardItems[4], clipboardItems[2], clipboardItems[3]].map((item, index) => (
        <li key={item.id} style={{ "--i": index } as CSSProperties}>
          {item.kind === "color" ? <span className="launcher-swatch" style={{ background: item.value }} /> : <span className="launcher-clip-icon">{item.kind === "link" ? icons.link : icons.snippets}</span>}
          <span><strong>{item.title}</strong>{item.app} · {item.time}</span>
        </li>
      ))}
    </ul>
  );
  if (id === "convert") return (
    <div className="launcher-preview-convert">
      <div className="launcher-orange" style={{ "--columns": imageSize.columns, "--rows": imageSize.rows } as CSSProperties} aria-label="An orange made of tiles" role="img">
        {image.map((cell) => <i key={`${cell.column}:${cell.row}`} data-background={!cell.subject || undefined} style={{ "--x": cell.column, "--y": cell.row, background: cell.color } as CSSProperties} />)}
      </div>
      <p className="launcher-chips"><span>HEIC</span>{icon(<path d="M5 12h14M13 6l6 6-6 6" />)}<span data-accent>PNG</span></p>
    </div>
  );
  if (id === "translation") return (
    <div className="launcher-preview-pair">
      <p><span className="launcher-preview-label">English</span>Hello</p>
      <p><span className="launcher-preview-label">French</span><strong>Bonjour</strong></p>
    </div>
  );
  if (id === "snippets") return (
    <div className="launcher-preview-pair">
      <p><span className="launcher-preview-label">Keyword</span><code>;thx</code></p>
      <p><span className="launcher-preview-label">Expands to</span><strong>Thank you.</strong></p>
    </div>
  );
  return (
    <div className="launcher-preview-video">
      <p className="launcher-preview-label">youtu.be/aqz-KE-bpKQ</p>
      <div className="launcher-progress"><i /></div>
      <p><strong>MP4</strong> · Sample download</p>
    </div>
  );
}

function LocalTime() {
  const [now, setNow] = useState<Date | null>(null);
  useEffect(() => {
    let timer: number;
    function tick() {
      const date = new Date();
      setNow(date);
      timer = window.setTimeout(tick, 60000 - date.getTime() % 60000);
    }
    tick();
    return () => clearTimeout(timer);
  }, []);
  const minutes = now?.getMinutes() ?? 0;
  const hours = now?.getHours() ?? 0;
  return (
    <div className="launcher-clock">
      {icon(<>
        <circle cx="12" cy="12" r="10" />
        <path d="M12 12V6" transform={`rotate(${hours * 30 + minutes / 2} 12 12)`} />
        <path d="M12 12V4" transform={`rotate(${minutes * 6} 12 12)`} stroke="var(--f-orange-light)" />
      </>)}
      <span>
        <strong>{now?.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" }) ?? "Clock"}</strong>
        {now?.toLocaleDateString("en-GB", { day: "numeric", month: "short" }) ?? "Local time"}
      </span>
    </div>
  );
}

const thumbnail = new Map<string, string>();
for (const { subject, column, row, color } of image) {
  if (subject) thumbnail.set(color, (thumbnail.get(color) ?? "") + `M${column} ${row}h.92v.92h-.92z`);
}

export default function Launcher({ onOpen }: { onOpen: (target: LauncherTarget) => void }) {
  const [query, setQuery] = useState("");
  const [expanded, setExpanded] = useState(false);
  const [selected, setSelected] = useState(0);
  const [copyState, setCopyState] = useState<"idle" | "copied" | "failed">("idle");
  const input = useRef<HTMLInputElement>(null);
  const id = useId();
  const { results, answer } = launcherResults(query);
  const active = results[selected];

  function search(value: string, open = value.length > 0) {
    setQuery(value);
    setSelected(0);
    setExpanded(open);
    setCopyState("idle");
  }

  function choose(value: string) {
    search(value, true);
    if (matchMedia("(pointer: coarse)").matches) {
      input.current?.blur();
    } else {
      input.current?.focus({ preventScroll: true });
    }
  }

  async function run(command = active) {
    if (!command) return;
    if (answer !== null) {
      try {
        await navigator.clipboard.writeText(answer);
        if (input.current?.value === query) setCopyState("copied");
      } catch {
        if (input.current?.value === query) setCopyState("failed");
      }
      return;
    }
    search("");
    input.current?.blur();
    onOpen(command.target);
  }

  function key(event: KeyboardEvent<HTMLInputElement>) {
    if (event.nativeEvent.isComposing) return;
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (!results.length) return;
      const down = event.key === "ArrowDown";
      setExpanded(true);
      const first = down ? 0 : results.length - 1;
      const next = (selected + (down ? 1 : -1) + results.length) % results.length;
      setSelected(expanded ? next : first);
    } else if (event.key === "Enter") {
      event.preventDefault();
      if (expanded) void run();
      else setExpanded(true);
    }
  }

  return (
    <section
      className="launcher-demo"
      aria-label="Try Foundry"
      data-expanded={expanded || undefined}
      onKeyDown={(event) => {
        if (event.key !== "Escape" || event.nativeEvent.isComposing || !expanded) return;
        event.preventDefault();
        search("");
        input.current?.focus({ preventScroll: true });
      }}
    >
      <div className="foundry-palette launcher">
        <div className="launcher-search">
          <span className="launcher-search-icon">{icon(<><circle cx="11" cy="11" r="6.5" /><path d="m16 16 4 4" /></>)}</span>
          <input
            ref={input}
            type="text"
            value={query}
            onChange={(event) => search(event.target.value)}
            onKeyDown={key}
            placeholder="Search commands…"
            aria-label="Search Foundry commands"
            role="combobox"
            aria-autocomplete="list"
            aria-expanded={expanded}
            aria-controls={`${id}-results`}
            aria-activedescendant={expanded && active ? `${id}-${active.id}` : undefined}
            autoComplete="off"
            autoCorrect="off"
            autoCapitalize="none"
            spellCheck={false}
            maxLength={100}
          />
          <button
            type="button"
            className="launcher-toggle"
            aria-expanded={expanded}
            aria-controls={`${id}-results`}
            aria-label={expanded ? "Close commands" : "Browse commands"}
            onClick={() => {
              if (expanded) search("");
              else choose("");
            }}
          >
            {expanded ? "Close" : "Browse"} <Key>{expanded ? "esc" : "↓"}</Key>
          </button>
        </div>
        {!expanded && (
          <div className="launcher-widgets">
            <button type="button" onClick={() => choose("png")}>
              <svg viewBox="0 0 16 16" aria-hidden="true" className="launcher-thumbnail">
                {Array.from(thumbnail, ([color, path]) => <path key={color} fill={color} d={path} />)}
              </svg>
              <span><strong>File Shelf</strong>1 HEIC</span>
            </button>
            <button type="button" onClick={() => choose("clip")}>
              <span className="launcher-clip-icon">{icons.clipboard}</span>
              <span><strong>Clipboard</strong>{clipboardItems.length} items</span>
            </button>
            <LocalTime />
          </div>
        )}
        <div className="launcher-main" hidden={!expanded} data-single={results.length === 1 || undefined}>
          <div className="launcher-results" role="listbox" id={`${id}-results`} aria-label="Commands">
            {expanded && results.map((command, index) => (
              <div
                key={command.id}
                id={`${id}-${command.id}`}
                className="launcher-row"
                role="option"
                aria-selected={index === selected}
                onPointerMove={() => setSelected(index)}
                onMouseDown={(event) => event.preventDefault()}
                onClick={() => run(command)}
              >
                <span className="launcher-icon">{icons[command.id]}</span>
                <span className="launcher-name">{answer !== null ? "Copy answer" : command.name}</span>
                {index === selected && <span className="launcher-enter" aria-hidden="true"><Key>↵</Key></span>}
              </div>
            ))}
          </div>
          {expanded && <div className="launcher-preview" role="status">
            {active ? <div className="launcher-preview-body" key={active.id}>
              <Preview id={active.id} expression={query.trim()} answer={answer} />
              {answer !== null && copyState !== "idle" && <p className="launcher-copy">
                {copyState === "copied" ? "Copied" : `Copy failed. Select ${answer} to copy it.`}
              </p>}
            </div> : <p>No matching commands.<br />Try “clip” or “24 × 18”.</p>}
          </div>}
        </div>
      </div>
      {!expanded && <div className="launcher-examples">
        Try
        {["24 × 18", "hello", ";thx", "png"].map((example) =>
          <button type="button" key={example} onClick={() => choose(example)}>{example}</button>)}
      </div>}
    </section>
  );
}
