"use client";

import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";

/**
 * The ⋯ menu at the end of a row (Inbox, Users): a short list of actions on
 * that one item.
 *
 * Drawn in a portal, fixed to the screen. Inside a list it would be cut off by
 * <main>'s scroll box on the last rows, which is what happened to the period
 * picker on a phone. It opens below the button, or above it when there is no
 * room, and never past the screen's edge. Escape, a press outside, a scroll
 * or a resize close it.
 */

export type RowMenuItem = {
  label: string;
  onSelect: () => void;
  /** Shown in red: an action with consequences (it should also confirm). */
  danger?: boolean;
  disabled?: boolean;
  /** Why it is disabled, as a tooltip. */
  hint?: string;
};

const WIDTH = 216;
const ITEM = 36;

export default function RowMenu({
  items,
  label,
  disabled = false,
}: {
  items: RowMenuItem[];
  /** What the menu is for, for screen readers ("More actions for …"). */
  label: string;
  disabled?: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [pos, setPos] = useState<{ top: number; left: number } | null>(null);
  const button = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);

  useLayoutEffect(() => {
    if (!open) return;
    const r = button.current?.getBoundingClientRect();
    if (!r) return;
    const height = items.length * ITEM + 12;
    const below = r.bottom + 4 + height < window.innerHeight;
    setPos({
      top: below ? r.bottom + 4 : Math.max(8, r.top - 4 - height),
      left: Math.min(Math.max(8, r.right - WIDTH), window.innerWidth - WIDTH - 8),
    });
  }, [open, items.length]);

  useEffect(() => {
    if (!open) return;
    const close = () => setOpen(false);
    const onDown = (e: PointerEvent) => {
      const t = e.target as Node;
      if (!menu.current?.contains(t) && !button.current?.contains(t)) close();
    };
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && close();
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    document.addEventListener("scroll", close, true);
    window.addEventListener("resize", close);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
      document.removeEventListener("scroll", close, true);
      window.removeEventListener("resize", close);
    };
  }, [open]);

  return (
    <>
      <button
        ref={button}
        type="button"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-label={label}
        onClick={() => setOpen((o) => !o)}
        disabled={disabled}
        className={`relative z-10 -mr-1 flex h-9 w-9 shrink-0 items-center justify-center rounded-lg text-gray-400 transition-colors hover:bg-gray-200/60 hover:text-gray-900 disabled:opacity-50 ${open ? "bg-gray-200/60 text-gray-900" : ""}`}
      >
        <svg className="h-[18px] w-[18px]" viewBox="0 0 24 24" fill="currentColor" aria-hidden>
          <circle cx="5" cy="12" r="1.8" />
          <circle cx="12" cy="12" r="1.8" />
          <circle cx="19" cy="12" r="1.8" />
        </svg>
      </button>
      {open &&
        pos &&
        createPortal(
          <div
            ref={menu}
            role="menu"
            aria-label={label}
            className="fixed z-[70] rounded-xl border border-gray-200 bg-surface p-1.5 shadow-lg"
            style={{ top: pos.top, left: pos.left, width: WIDTH }}
          >
            {items.map((it) => (
              <button
                key={it.label}
                type="button"
                role="menuitem"
                disabled={it.disabled}
                title={it.hint}
                onClick={() => {
                  setOpen(false);
                  it.onSelect();
                }}
                className={`flex h-9 w-full items-center rounded-lg px-3 text-left text-[13.5px] transition-colors disabled:cursor-not-allowed disabled:opacity-40 ${
                  it.danger ? "text-critical-700 hover:bg-critical-50" : "text-gray-700 hover:bg-gray-100 hover:text-gray-900"
                }`}
              >
                {it.label}
              </button>
            ))}
          </div>,
          document.body,
        )}
    </>
  );
}

/** Copy to the clipboard; false when the browser refused. */
export async function copyText(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    return false;
  }
}
