import { ForbiddenException, NotFoundException } from '@nestjs/common';
import { NotificationsService } from './notifications.service';

/**
 * Reply and Mark as read from a chat notification, now served by the API
 * instead of the app writing to Supabase (CLAUDE.md, "Data access"). The
 * service client bypasses RLS, so the participant check the RLS policy used to
 * make is the service's job: these pin it.
 */

type Call = { table: string; op: string; filters: Array<[string, string, unknown]>; values?: unknown };

function fakeSupabase(opts: { chat?: { user1: string; user2: string } | null; insertError?: { code: string; message: string } | null }) {
  const calls: Call[] = [];
  const builder = (table: string) => {
    const call: Call = { table, op: 'select', filters: [] };
    const chain: any = {
      select: () => chain,
      update: (values: unknown) => ((call.op = 'update'), (call.values = values), chain),
      insert: (values: unknown) => {
        call.op = 'insert';
        call.values = values;
        calls.push(call);
        return Promise.resolve({ error: opts.insertError ?? null });
      },
      eq: (c: string, v: unknown) => (call.filters.push(['eq', c, v]), chain),
      neq: (c: string, v: unknown) => (call.filters.push(['neq', c, v]), chain),
      maybeSingle: () => (calls.push(call), Promise.resolve({ data: opts.chat ?? null, error: null })),
      then: (resolve: (v: unknown) => void) => (calls.push(call), resolve({ error: null })),
    };
    return chain;
  };
  return { calls, client: { from: builder } };
}

function service(fake: ReturnType<typeof fakeSupabase>) {
  const s = new NotificationsService(fake as any, {} as any);
  const pushes: unknown[] = [];
  (s as any).sendChatNotification = async (p: unknown) => (pushes.push(p), { ok: true, message: 'ok' });
  return { s, pushes };
}

const CHAT = { user1: 'alice', user2: 'bob' };

describe('chat notification actions', () => {
  it('refuses someone who is not in the chat, for both actions', async () => {
    const fake = fakeSupabase({ chat: CHAT });
    const { s } = service(fake);
    await expect(s.markChatRead({ chatId: 'c1', userId: 'mallory' })).rejects.toBeInstanceOf(NotFoundException);
    await expect(s.replyToChat({ chatId: 'c1', senderId: 'mallory', content: 'hi' })).rejects.toBeInstanceOf(NotFoundException);
    expect(fake.calls.filter((c) => c.op !== 'select')).toEqual([]);
  });

  it('mark as read stamps only the other person\'s unseen messages, then zeroes the reader\'s count', async () => {
    const fake = fakeSupabase({ chat: CHAT });
    const { s } = service(fake);
    await s.markChatRead({ chatId: 'c1', userId: 'bob' });
    const seen = fake.calls.find((c) => c.table === 'chat_messages' && c.op === 'update')!;
    expect(seen.filters).toEqual([['eq', 'chat_id', 'c1'], ['neq', 'sender_id', 'bob'], ['neq', 'status', 'seen']]);
    expect((seen.values as any).status).toBe('seen');
    const count = fake.calls.find((c) => c.table === 'chats' && c.op === 'update')!;
    expect(count.values).toEqual({ user2_unread_count: 0 });
  });

  it('a reply is stored as the sender with the app\'s id, pushed, and reads the chat', async () => {
    const fake = fakeSupabase({ chat: CHAT });
    const { s, pushes } = service(fake);
    const id = '6f1c2b8e-1d2a-4c3b-9e8f-0a1b2c3d4e5f';
    const out = await s.replyToChat({ chatId: 'c1', senderId: 'alice', content: 'On my way', messageId: id });
    expect(out).toEqual({ ok: true, id });
    expect(fake.calls.find((c) => c.op === 'insert')!.values).toEqual({ id, chat_id: 'c1', sender_id: 'alice', content: 'On my way', type: 'text' });
    expect(pushes).toEqual([{ chatId: 'c1', senderId: 'alice', messagePreview: 'On my way' }]);
    expect(fake.calls.some((c) => c.table === 'chat_messages' && c.op === 'update')).toBe(true);
  });

  it('a retried reply (id already stored) is not a failure and is not pushed twice', async () => {
    const fake = fakeSupabase({ chat: CHAT, insertError: { code: '23505', message: 'duplicate key' } });
    const { s, pushes } = service(fake);
    await expect(s.replyToChat({ chatId: 'c1', senderId: 'alice', content: 'hi', messageId: '6f1c2b8e-1d2a-4c3b-9e8f-0a1b2c3d4e5f' })).resolves.toMatchObject({ ok: true });
    expect(pushes).toEqual([]);
  });

  it('a restricted sender is refused (the moderation trigger, migration 116)', async () => {
    const fake = fakeSupabase({ chat: CHAT, insertError: { code: '42501', message: 'HELP24_ACCOUNT_RESTRICTED' } });
    const { s, pushes } = service(fake);
    await expect(s.replyToChat({ chatId: 'c1', senderId: 'alice', content: 'hi' })).rejects.toBeInstanceOf(ForbiddenException);
    expect(pushes).toEqual([]);
  });
});
