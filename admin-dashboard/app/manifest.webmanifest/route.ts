import { NextResponse } from "next/server";
import { isPartnerHost } from "@/lib/partners/hosts";

/**
 * GET /manifest.webmanifest: the console as an installable app, "Help24 Admin".
 *
 * Served from code, not /public, for one line: `related_applications` names
 * this very manifest by its full address, which is what lets a browser tab ask
 * navigator.getInstalledRelatedApps() whether the console is already on the
 * home screen (components/pwa/InstallBanner.tsx), on production and on a
 * phone testing a local build alike.
 *
 * The light tile is on purpose: the member app's icon is the dark one, and an
 * admin who has both on one phone should tell them apart at a glance.
 */
export function GET(request: Request) {
  const host = request.headers.get("x-forwarded-host") ?? request.headers.get("host");
  if (!host || isPartnerHost(host)) return new NextResponse("Not found", { status: 404 });
  const local = /^(localhost|127\.0\.0\.1)(:\d+)?$/.test(host);
  const proto = request.headers.get("x-forwarded-proto") ?? (local ? "http" : "https");
  const self = `${proto}://${host}/manifest.webmanifest`;

  const manifest = {
    id: "/dashboard",
    name: "Help24 Admin",
    short_name: "Help24 Admin",
    description: "Run Help24: requests, payments, people and safety.",
    start_url: "/dashboard",
    scope: "/",
    display: "standalone",
    orientation: "portrait",
    background_color: "#F5F3EF",
    theme_color: "#FAF9F7",
    icons: [
      { src: "/app-icons/icon-192.png", sizes: "192x192", type: "image/png", purpose: "any" },
      { src: "/app-icons/icon-512.png", sizes: "512x512", type: "image/png", purpose: "any" },
      { src: "/app-icons/icon-maskable-512.png", sizes: "512x512", type: "image/png", purpose: "maskable" },
    ],
    related_applications: [{ platform: "webapp", url: self }],
  };
  return new NextResponse(JSON.stringify(manifest), {
    headers: { "content-type": "application/manifest+json", "cache-control": "public, max-age=3600" },
  });
}
