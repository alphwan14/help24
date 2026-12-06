import { BadRequestException } from '@nestjs/common';
import { searchTerm, SupportService } from './support.service';
import { photoFor } from '../admin/auth/admin-auth.service';

/** The Inbox redesign (migration 150): search, unread/junk, bulk, photos. */

describe('Inbox search term', () => {
  it('drops the punctuation a PostgREST or() filter cannot escape', () => {
    expect(searchTerm('a,b(c)d"e\'f')).toBe('a b c d e f');
  });
  it('matches % and _ literally', () => {
    expect(searchTerm('50%_off')).toBe('50\\%\\_off');
  });
  it('ignores one letter and blank input', () => {
    expect(searchTerm('a')).toBeNull();
    expect(searchTerm('   ')).toBeNull();
    expect(searchTerm(undefined)).toBeNull();
  });
  it('is capped at 100 characters', () => {
    expect(searchTerm('x'.repeat(300))!.length).toBe(100);
  });
});

describe('Inbox bulk actions', () => {
  function serviceRecording() {
    const updates: Array<{ patch: Record<string, unknown>; ids: string[] }> = [];
    const db = {
      from: () => ({
        update: (patch: Record<string, unknown>) => ({
          in: (_col: string, ids: string[]) => ({
            select: () => {
              updates.push({ patch, ids });
              return Promise.resolve({ data: ids.map((id) => ({ id })), error: null });
            },
          }),
        }),
      }),
    };
    const s = new SupportService({ client: db } as never, {} as never, {} as never, {} as never);
    return { s, updates };
  }
  const admin = { id: 'admin-1', email: 'a@help24.co.ke', name: 'A', role: 'support_agent' as const };

  it.each([
    ['read', (p: Record<string, unknown>) => typeof p.staff_read_at === 'string'],
    ['unread', (p: Record<string, unknown>) => p.staff_read_at === null],
    ['junk', (p: Record<string, unknown>) => typeof p.junk_at === 'string' && p.junk_by === 'admin-1'],
    ['unjunk', (p: Record<string, unknown>) => p.junk_at === null && p.junk_by === null],
    ['close', (p: Record<string, unknown>) => p.status === 'closed'],
    ['reopen', (p: Record<string, unknown>) => p.status === 'open'],
  ])('%s writes what the single action writes', async (action, check) => {
    const { s, updates } = serviceRecording();
    const out = await s.bulk(['c1', 'c2', 'c1'], action, admin);
    expect(out).toEqual({ action, updated: 2 });
    expect(updates[0].ids).toEqual(['c1', 'c2']);
    expect(check(updates[0].patch)).toBe(true);
  });

  it('never deletes, and refuses an unknown action or an empty selection', async () => {
    const { s } = serviceRecording();
    await expect(s.bulk(['c1'], 'delete', admin)).rejects.toBeInstanceOf(BadRequestException);
    await expect(s.bulk([], 'read', admin)).rejects.toBeInstanceOf(BadRequestException);
  });
});

describe('Admin account photo', () => {
  it('prefers the Help24 profile photo, then the sign-in provider photo', () => {
    expect(photoFor({ avatar_url: 'https://a/x.jpg' }, { picture: 'https://g/p.jpg' })).toBe('https://a/x.jpg');
    expect(photoFor({ profile_image: 'https://a/y.jpg' }, null)).toBe('https://a/y.jpg');
    expect(photoFor({}, { avatar_url: 'https://g/a.jpg' })).toBe('https://g/a.jpg');
    expect(photoFor(null, { picture: 'https://g/p.jpg' })).toBe('https://g/p.jpg');
  });
  it('ignores anything that is not an https link', () => {
    expect(photoFor({ avatar_url: 'javascript:alert(1)' }, { picture: 'http://plain/p.jpg' })).toBeNull();
  });
});
