import type { Metadata, Viewport } from "next";

/**
 * The console as an installable app (public/manifest.webmanifest). Linked from
 * the admin pages only (the dashboard, sign-in and the lock screen), never
 * from the partner portal, which shares this codebase but is not this app.
 */
export const adminAppMetadata: Metadata = {
  manifest: "/manifest.webmanifest",
  applicationName: "Help24 Admin",
  appleWebApp: { capable: true, title: "Help24 Admin", statusBarStyle: "default" },
  icons: {
    icon: [
      { url: "/favicon.svg?v=2", type: "image/svg+xml" },
      { url: "/favicon-32.png?v=2", type: "image/png", sizes: "32x32" },
    ],
    shortcut: "/favicon-32.png?v=2",
    apple: "/app-icons/apple-touch-icon.png",
  },
};

/** The phone's status bar follows the page colour in each theme. */
export const adminAppViewport: Viewport = {
  themeColor: [
    { media: "(prefers-color-scheme: light)", color: "#FAF9F7" },
    { media: "(prefers-color-scheme: dark)", color: "#0E1114" },
  ],
};
