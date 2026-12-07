/**
 * The dashboard's view tabs (owner's redesign, 2026-12-07): flat words, the
 * current one on a soft fill, never a black pill. Shared by every page whose
 * views are links (server filters) so they match RecordList's own.
 */
const CHIP = "inline-flex h-8 shrink-0 items-center gap-2 rounded-lg px-3 text-[13px] whitespace-nowrap transition-colors";
export const CHIP_OFF = `${CHIP} text-gray-600 hover:bg-surface hover:text-gray-900`;
export const CHIP_ON = `${CHIP} bg-surface font-semibold text-gray-900`;
/** The row the tabs sit in: one line that scrolls sideways on a phone. */
export const CHIP_ROW = "-mx-1 flex gap-1 overflow-x-auto px-1 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden";
