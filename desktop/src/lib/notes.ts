import type { JobFinishedPayload } from "@/types/archive";

/** More would only slow the window down. */
const MAX_NOTES = 200;

export interface OutcomeNotes {
  /** Above the list, or null if there is none. */
  title: string | null;
  notes: string[];
  /** Files that open without a warning although the archive was downloaded. */
  lostMarks: string | null;
}

/** What the user has to know about the end of a job, or null if there is nothing. */
export function outcomeNotes(outcome: JobFinishedPayload | null): OutcomeNotes | null {
  if (!outcome) return null;
  const skipped = outcome.summary?.skipped ?? outcome.testSummary?.skipped ?? [];
  const unmarked = outcome.unmarkedFiles ?? 0;
  if (skipped.length === 0 && unmarked === 0) return null;

  const notes = skipped.slice(0, MAX_NOTES).map((note) => `${note.path}: ${note.reason}`);
  if (skipped.length > MAX_NOTES) notes.push(`… and ${skipped.length - MAX_NOTES} more`);
  // Not every one is about an entry that is missing: it can also have got another name.
  const title = skipped.length === 0 ? null : `Notes (${skipped.length})`;
  const lostMarks =
    unmarked === 0
      ? null
      : `Files without the internet mark: ${unmarked}. The system will not warn before it opens them.`;
  return { title, notes, lostMarks };
}
