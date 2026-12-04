"use client";

import { useEffect, useLayoutEffect, useRef, useState, useTransition } from "react";
import { createPortal } from "react-dom";
import { usePathname, useRouter } from "next/navigation";
import { PERIOD_OPTIONS, type PeriodKey } from "@/lib/periods";

export const PERIOD_COOKIE = "h24_period";

/**
 * The period for Growth, Geography and Revenue: one drop-down, two groups
 * (days, months). The choice goes into the URL (shareable, back button works)
 * and a cookie, so switching tabs keeps the same period.
 */
export default function PeriodSelect({ value, range }: { value: PeriodKey; range: string }) {
  const router = useRouter();
  const pathname = usePathname();
  const [open, setOpen] = useState(false);
  const [pending, startTransition] = useTransition();
  const button = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);
  const [place, setPlace] = useState<{ top: number; left: number; width: number } | null>(null);
  const [sheet, setSheet] = useState(false);
  const current = PERIOD_OPTIONS.find((o) => o.key === value)!;

  // Where the menu goes. It is drawn in a portal, not inside the page: on a
  // phone <main> is its own scroll box, and a menu inside it was cut off below
  // the last card and, under a narrow button ("Today"), ran off the left edge.
  // Phones get a bottom sheet; wider screens a menu under the button, kept on
  // screen.
  useLayoutEffect(() => {
    if (!open) return;
    const measure = () => {
      const narrow = !window.matchMedia("(min-width: 640px)").matches;
      setSheet(narrow);
      const r = button.current?.getBoundingClientRect();
      if (!r || narrow) return setPlace(null);
      const width = Math.max(224, r.width);
      const left = Math.min(Math.max(8, r.left), window.innerWidth - width - 8);
      setPlace({ top: r.bottom + 6, left, width });
    };
    measure();
    window.addEventListener("resize", measure);
    return () => window.removeEventListener("resize", measure);
  }, [open]);

  useEffect(() => {
    if (!open) return;
    const onDown = (e: PointerEvent) => {
      const t = e.target as Node;
      if (!menu.current?.contains(t) && !button.current?.contains(t)) setOpen(false);
    };
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && setOpen(false);
    // The page scrolling under an anchored menu would leave it floating.
    const onScroll = (e: Event) => !sheet && !menu.current?.contains(e.target as Node) && setOpen(false);
    document.addEventListener("pointerdown", onDown);
    document.addEventListener("keydown", onKey);
    document.addEventListener("scroll", onScroll, true);
    return () => {
      document.removeEventListener("pointerdown", onDown);
      document.removeEventListener("keydown", onKey);
      document.removeEventListener("scroll", onScroll, true);
    };
  }, [open, sheet]);

  function choose(key: PeriodKey) {
    setOpen(false);
    document.cookie = `${PERIOD_COOKIE}=${key}; path=/dashboard; max-age=${60 * 60 * 24 * 180}; samesite=lax`;
    startTransition(() => router.push(`${pathname}?period=${key}`, { scroll: false }));
  }

  const options = (["days", "months"] as const).map((g) => (
    <div key={g} className="py-1 first:pt-0.5">
      <p className="px-2.5 pb-1 text-[11px] font-medium text-gray-400">{g === "days" ? "Days" : "Months"}</p>
      {PERIOD_OPTIONS.filter((o) => o.group === g).map((o) => (
        <button
          key={o.key}
          role="option"
          aria-selected={o.key === value}
          onClick={() => choose(o.key)}
          className={[
            "w-full flex items-center justify-between px-2.5 rounded-lg transition-colors",
            sheet ? "h-12 text-[15px]" : "h-9 text-[13.5px]",
            o.key === value ? "bg-gray-100 text-gray-900 font-medium" : "text-gray-700 hover:bg-gray-50",
          ].join(" ")}
        >
          {o.label}
          {o.key === value && <Check className="w-4 h-4 text-gray-900" />}
        </button>
      ))}
    </div>
  ));

  return (
    <div className="relative">
      <button
        ref={button}
        type="button"
        onClick={() => setOpen((o) => !o)}
        aria-haspopup="listbox"
        aria-expanded={open}
        className="flex items-center gap-2.5 h-10 pl-3.5 pr-3 rounded-lg border border-gray-200 bg-surface hover:border-gray-300 transition-colors text-left max-w-full"
      >
        <CalendarIcon className="w-4 h-4 text-gray-400 shrink-0" />
        <span className="min-w-0">
          <span className="block text-[13px] font-semibold text-gray-900 leading-tight">{current.label}</span>
          <span className="block text-[11px] text-gray-500 leading-tight truncate">{pending ? "Loading" : range}</span>
        </span>
        <Chevron className={["w-4 h-4 text-gray-400 shrink-0 transition-transform", open ? "rotate-180" : ""].join(" ")} />
      </button>

      {open &&
        (sheet || place) &&
        createPortal(
          sheet ? (
            <div className="fixed inset-0 z-[70] flex items-end bg-black/40" role="presentation">
              <div
                ref={menu}
                role="listbox"
                aria-label="Period"
                className="w-full max-h-[85vh] overflow-y-auto rounded-t-2xl border-t border-gray-200 bg-surface px-3 pt-2 shadow-lg"
                style={{ paddingBottom: "max(12px, env(safe-area-inset-bottom))" }}
              >
                <div className="mx-auto mb-2 mt-1 h-1 w-10 rounded-full bg-gray-200" aria-hidden="true" />
                <p className="px-2.5 pb-2 text-[15px] font-semibold text-gray-900">Period</p>
                {options}
              </div>
            </div>
          ) : (
            <div
              ref={menu}
              role="listbox"
              aria-label="Period"
              className="fixed z-[70] max-h-[70vh] overflow-y-auto rounded-xl border border-gray-200 bg-surface p-1.5 shadow-lg"
              style={{ top: place!.top, left: place!.left, width: place!.width }}
            >
              {options}
            </div>
          ),
          document.body,
        )}
    </div>
  );
}

function CalendarIcon({ className }: { className?: string }) {
  return (
    <svg className={className} fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={1.75} aria-hidden>
      <path strokeLinecap="round" strokeLinejoin="round" d="M6.75 3v2.25M17.25 3v2.25M3 18.75V7.5a2.25 2.25 0 012.25-2.25h13.5A2.25 2.25 0 0121 7.5v11.25m-18 0A2.25 2.25 0 005.25 21h13.5A2.25 2.25 0 0021 18.75m-18 0v-7.5A2.25 2.25 0 015.25 9h13.5A2.25 2.25 0 0121 11.25v7.5" />
    </svg>
  );
}
function Chevron({ className }: { className?: string }) {
  return (
    <svg className={className} fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2} aria-hidden>
      <path strokeLinecap="round" strokeLinejoin="round" d="M19.5 8.25l-7.5 7.5-7.5-7.5" />
    </svg>
  );
}
function Check({ className }: { className?: string }) {
  return (
    <svg className={className} fill="none" viewBox="0 0 24 24" stroke="currentColor" strokeWidth={2.25} aria-hidden>
      <path strokeLinecap="round" strokeLinejoin="round" d="M4.5 12.75l6 6 9-13.5" />
    </svg>
  );
}
