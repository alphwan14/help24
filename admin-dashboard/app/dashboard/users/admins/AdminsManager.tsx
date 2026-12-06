"use client";

import { useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import type { AdminRole, AdminUser, LinkCandidate, PendingInvite } from "@/lib/api";
import PersonPicker from "@/components/PersonPicker";
import { ACTIVITY_LABELS, ACTIVITY_MEANING, ACTIVITY_STYLES, activityState, agoLabel, lastActiveAt } from "@/lib/activity";
import PersonAvatar from "@/components/PersonAvatar";
import {
  sendInvite,
  revokeInvite,
  updateAdminRole,
  deactivateAdmin,
  reactivateAdmin,
} from "@/lib/admin-actions";

const ROLES: AdminRole[] = ["support_agent", "senior_admin", "super_admin"];
const ROLE_LABELS: Record<AdminRole, string> = {
  support_agent: "Support Agent",
  senior_admin: "Senior Admin",
  super_admin: "Super Admin",
};

function fmtDate(iso: string | null) {
  if (!iso) return "—";
  return new Date(iso).toLocaleDateString("en-KE", {
    day: "2-digit",
    month: "short",
    year: "numeric",
  });
}

export default function AdminsManager({
  currentAdminId,
  currentAdminEmail,
  currentAdminRole,
  admins,
  deactivated,
  invites,
  presence,
}: {
  currentAdminId: string;
  currentAdminEmail: string;
  currentAdminRole: AdminRole;
  admins: AdminUser[];
  /** Hidden by default; shown only behind "Show deactivated". */
  deactivated: AdminUser[];
  invites: PendingInvite[];
  /** Last console heartbeat per admin id (migration 132); null = not recorded yet. */
  presence: Record<string, string | null> | null;
}) {
  const router = useRouter();
  const [isPending, startTransition] = useTransition();
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [inviteLink, setInviteLink] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const [showDeactivated, setShowDeactivated] = useState(false);

  // Invite form. The PERSON comes first: an invitation names the Help24 account
  // it is for, so accepting it links the new login with no manual step.
  const [invitePerson, setInvitePerson] = useState<LinkCandidate | null>(null);
  const [inviteEmail, setInviteEmail] = useState("");
  const [inviteRole, setInviteRole] = useState<AdminRole>("support_agent");

  function choosePerson(person: LinkCandidate | null) {
    setInvitePerson(person);
    // Prefill with their app email; it stays editable, because the address they
    // sign in to the dashboard with may differ from the one the app knows.
    setInviteEmail(person?.email ?? "");
  }

  function reset() {
    setError(null);
    setNotice(null);
  }

  function handleInvite(e: React.FormEvent) {
    e.preventDefault();
    reset();
    setInviteLink(null);
    if (!invitePerson) {
      setError("Choose the Help24 account this invitation is for.");
      return;
    }
    const fd = new FormData();
    fd.set("email", inviteEmail.trim());
    fd.set("role", inviteRole);
    fd.set("help24UserId", invitePerson.id);
    startTransition(async () => {
      const res = await sendInvite(fd);
      if (!res.ok || !res.data) {
        setError(res.error ?? "Could not create invite.");
        return;
      }
      setInviteLink(res.data.inviteLink);
      setInviteEmail("");
      setInvitePerson(null);
      setNotice(`Invite created for ${res.data.email}.`);
      router.refresh();
    });
  }

  function handleRoleChange(id: string, role: AdminRole) {
    reset();
    startTransition(async () => {
      const res = await updateAdminRole(id, role);
      if (!res.ok) setError(res.error ?? "Could not update role.");
      else {
        setNotice("Role updated.");
        router.refresh();
      }
    });
  }

  function handleDeactivate(id: string, email: string) {
    reset();
    if (!confirm(`Deactivate ${email}? Their access is revoked immediately.`)) return;
    startTransition(async () => {
      const res = await deactivateAdmin(id);
      if (!res.ok) setError(res.error ?? "Could not deactivate admin.");
      else {
        setNotice(`${email} deactivated.`);
        router.refresh();
      }
    });
  }

  function handleReactivate(id: string, email: string) {
    reset();
    if (!confirm(`Reactivate ${email}? They can sign in to the console again with their current role.`)) return;
    startTransition(async () => {
      const res = await reactivateAdmin(id);
      if (!res.ok) setError(res.error ?? "Could not reactivate admin.");
      else {
        setNotice(`${email} reactivated.`);
        router.refresh();
      }
    });
  }

  function handleRevoke(id: string, email: string) {
    reset();
    startTransition(async () => {
      const res = await revokeInvite(id);
      if (!res.ok) setError(res.error ?? "Could not revoke invite.");
      else {
        setNotice(`Invite for ${email} revoked.`);
        router.refresh();
      }
    });
  }

  return (
    <div className="space-y-6">
      {/* Connected-as header — explicit, never hidden state. */}
      <div className="flex items-center gap-2 text-sm">
        <span className="w-2 h-2 rounded-full bg-emerald-500 shrink-0" />
        <span className="text-gray-500">Connected as</span>
        <span className="font-semibold text-gray-900">{currentAdminEmail}</span>
        <span className="badge bg-indigo-100 text-indigo-700">
          {ROLE_LABELS[currentAdminRole] ?? currentAdminRole}
        </span>
      </div>

      {/* Banners */}
      {error && (
        <div className="p-3 bg-red-50 border border-red-200 rounded-lg text-sm text-red-600">{error}</div>
      )}
      {notice && (
        <div className="p-3 bg-green-50 border border-green-200 rounded-lg text-sm text-green-700">{notice}</div>
      )}

      {/* Invite form */}
      <div className="card p-5 space-y-4">
        <div>
          <h2 className="text-base font-bold text-gray-900">Invite an admin</h2>
          <p className="text-sm text-gray-500 mt-0.5">
            Admins join by invitation only. Choose who it is for (they must already use the Help24 app), and
            accepting the link signs them straight in. The link is single-use and expires in 7 days.
          </p>
        </div>
        <form onSubmit={handleInvite} className="space-y-3">
          <div>
            <p className="text-xs font-semibold text-gray-600 mb-1.5">1. Who is this for?</p>
            <PersonPicker selected={invitePerson} onSelect={choosePerson} />
          </div>
          {invitePerson && (
            <div className="flex flex-col sm:flex-row gap-3 sm:items-end">
              <label className="flex-1">
                <span className="block text-xs font-semibold text-gray-600 mb-1.5">2. Email they will sign in with</span>
                <input
                  type="email"
                  value={inviteEmail}
                  onChange={(e) => setInviteEmail(e.target.value)}
                  className="input w-full"
                  placeholder="their.login@example.com"
                  required
                />
              </label>
              <label>
                <span className="block text-xs font-semibold text-gray-600 mb-1.5">3. Role</span>
                <select
                  value={inviteRole}
                  onChange={(e) => setInviteRole(e.target.value as AdminRole)}
                  className="input sm:w-44"
                >
                  {ROLES.map((r) => (
                    <option key={r} value={r}>
                      {ROLE_LABELS[r]}
                    </option>
                  ))}
                </select>
              </label>
              <button type="submit" disabled={isPending} className="btn-primary disabled:opacity-50">
                {isPending ? "Working…" : "Create invite"}
              </button>
            </div>
          )}
        </form>

        {inviteLink && (
          <div className="p-3 rounded-lg bg-amber-50 border border-amber-200">
            <p className="text-xs font-semibold text-amber-800 mb-1">Invite link. Share it securely</p>
            <div className="flex gap-2">
              <code className="flex-1 text-xs bg-surface border border-amber-200 rounded p-2 font-mono break-all">
                {inviteLink}
              </code>
              <button
                type="button"
                onClick={() => {
                  navigator.clipboard.writeText(inviteLink);
                  setCopied(true);
                }}
                className="shrink-0 text-xs font-semibold px-3 rounded-lg bg-caution-100 text-caution-700 border border-caution-300 hover:bg-caution-200"
              >
                {copied ? "Copied" : "Copy"}
              </button>
            </div>
          </div>
        )}
      </div>

      {/* Pending invites */}
      {invites.length > 0 && (
        <div className="card p-5">
          <h3 className="text-sm font-bold text-gray-900 mb-3">
            Pending invites ({invites.length})
          </h3>
          <ul className="divide-y divide-gray-50">
            {invites.map((inv) => (
              <li key={inv.id} className="py-2.5 flex items-center justify-between gap-3">
                <div className="min-w-0">
                  <p className="text-sm text-gray-800 truncate">{inv.email}</p>
                  <p className="text-xs text-gray-400">
                    <span className="badge bg-indigo-100 text-indigo-700 mr-2">
                      {ROLE_LABELS[inv.role]}
                    </span>
                    expires {fmtDate(inv.expires_at)}
                  </p>
                </div>
                <button
                  onClick={() => handleRevoke(inv.id, inv.email)}
                  disabled={isPending}
                  className="text-xs font-semibold text-red-600 hover:underline disabled:opacity-50"
                >
                  Revoke
                </button>
              </li>
            ))}
          </ul>
        </div>
      )}

      {/* Admins table */}
      <div className="card overflow-hidden">
        <div className="px-5 py-3 border-b border-gray-100">
          <h3 className="text-sm font-bold text-gray-900">
            Admins ({admins.length})
          </h3>
        </div>
        <div className="overflow-x-auto">
          <table className="w-full text-sm min-w-[640px]">
            <thead>
              <tr className="border-b border-gray-100 bg-gray-50/80 text-left text-[11px] font-semibold text-gray-400 uppercase tracking-wider">
                <th className="px-4 py-3">Admin</th>
                <th className="px-4 py-3">Role</th>
                <th className="px-4 py-3">Account</th>
                <th className="px-4 py-3">Activity</th>
                <th className="px-4 py-3"></th>
              </tr>
            </thead>
            <tbody className="divide-y divide-gray-50">
              {admins.map((a) => {
                const isSelf = a.id === currentAdminId;
                return (
                  <tr key={a.id} className="hover:bg-gray-50/60">
                    <td className="px-4 py-3">
                      <div className="flex items-center gap-3">
                        <PersonAvatar name={a.name || a.email} size={32} />
                        <div className="min-w-0">
                          <p className="font-medium text-gray-900">
                            {a.name || "—"}
                            {isSelf && <span className="ml-2 text-xs text-green-600">you</span>}
                          </p>
                          <p className="text-xs text-gray-400">{a.email}</p>
                        </div>
                      </div>
                    </td>
                    <td className="px-4 py-3">
                      <select
                        value={a.role}
                        disabled={isPending || !a.active}
                        onChange={(e) => handleRoleChange(a.id, e.target.value as AdminRole)}
                        className="input py-1 text-xs w-36 disabled:opacity-60"
                      >
                        {ROLES.map((r) => (
                          <option key={r} value={r}>
                            {ROLE_LABELS[r]}
                          </option>
                        ))}
                      </select>
                    </td>
                    <td className="px-4 py-3">
                      {a.active ? (
                        <span className="badge bg-green-100 text-green-700">active</span>
                      ) : (
                        <span className="badge bg-gray-100 text-gray-500">disabled</span>
                      )}
                    </td>
                    <td className="px-4 py-3">
                      <ConsoleActivity seenAt={presence ? (presence[a.id] ?? null) : undefined} signedInAt={a.last_login_at} />
                    </td>
                    <td className="px-4 py-3 text-right">
                      {a.active && !isSelf && (
                        <button
                          onClick={() => handleDeactivate(a.id, a.email)}
                          disabled={isPending}
                          className="text-xs font-semibold text-red-600 hover:underline disabled:opacity-50"
                        >
                          Deactivate
                        </button>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      </div>

      {deactivated.length > 0 && (
        <div className="text-xs text-gray-400">
          <button
            type="button"
            onClick={() => setShowDeactivated((v) => !v)}
            aria-expanded={showDeactivated}
            className="hover:text-gray-600 hover:underline"
          >
            {showDeactivated ? "Hide deactivated" : `Show deactivated (${deactivated.length})`}
          </button>
          {showDeactivated && (
            <ul className="mt-2 divide-y divide-gray-100 rounded-lg border border-gray-100">
              {deactivated.map((a) => (
                <li key={a.id} className="flex items-center justify-between gap-3 px-3 py-2">
                  <span className="min-w-0 truncate text-gray-500">
                    {a.name || "No name"}, {a.email}, {ROLE_LABELS[a.role]}
                  </span>
                  <button
                    type="button"
                    onClick={() => handleReactivate(a.id, a.email)}
                    disabled={isPending}
                    className="shrink-0 font-semibold text-gray-600 hover:text-gray-900 hover:underline disabled:opacity-50"
                  >
                    Reactivate
                  </button>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
    </div>
  );
}

/**
 * Whether an admin is using the console — the same states as a member's
 * activity (lib/activity.ts), read from the console heartbeat (migration 132)
 * and, for older visits, the last time they connected.
 * `seenAt` undefined = presence is not recorded yet (before 132).
 */
function ConsoleActivity({ seenAt, signedInAt }: { seenAt: string | null | undefined; signedInAt: string | null }) {
  if (seenAt === undefined && !signedInAt) return <span className="text-xs text-gray-400">Not recorded yet</span>;
  const now = Date.now();
  const input = { is_online: true, last_seen: seenAt ?? null, last_login: signedInAt };
  const state = activityState(input, now);
  const label = state === "online" ? "In the console now" : state === "never" ? "Never signed in" : ACTIVITY_LABELS[state];
  return (
    <span className="inline-flex flex-col gap-0.5" title={state === "online" ? "Has the console open right now" : ACTIVITY_MEANING[state]}>
      <span className={`badge ${ACTIVITY_STYLES[state]} whitespace-nowrap`}>{label}</span>
      {state !== "online" && state !== "never" && (
        <span className="text-[11px] text-gray-400 tabular-nums">{agoLabel(lastActiveAt(input), now)}</span>
      )}
    </span>
  );
}
