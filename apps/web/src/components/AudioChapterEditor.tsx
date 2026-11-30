import { useId, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { z } from "zod";
import { failureKind } from "../api/errors";
import { useSession } from "../queries";
import { clockTime } from "../reader/progress";
import { useServices } from "../services";
import { ErrorPanel, Loading } from "./States";

const chapterSchema = z.object({
  title: z.string().nullable(),
  start_seconds: z.number().nonnegative(),
  end_seconds: z.number().positive(),
});
const chaptersSchema = z.array(chapterSchema).max(512);
const editorSchema = z.object({
  asset_id: z.string(),
  revision: z.string(),
  duration_seconds: z.number().nullable(),
  chapters: chaptersSchema,
  asin: z.string().nullable(),
  custom: z.boolean(),
});
const editorAnswer = z.object({ account: z.string(), editor: editorSchema });
const chapterList = editorAnswer.extend({
  editor: editorSchema.nullable(),
  files: z.array(z.object({ id: z.string(), filename: z.string() })),
});
const matchAnswer = z.object({ account: z.string(), revision: z.string(), chapters: chaptersSchema });
const marketplaces = [["us", "US"], ["uk", "UK"], ["au", "Australia"], ["ca", "Canada"], ["de", "Germany"], ["es", "Spain"], ["fr", "France"], ["in", "India"], ["it", "Italy"], ["jp", "Japan"]] as const;

type Editor = z.infer<typeof editorSchema>;
type Chapter = z.infer<typeof chapterSchema>;

export function AudioChapterEditor({ publicationId }: { publicationId: string }) {
  const [open, setOpen] = useState(false);
  const session = useSession();
  if (session.data?.admin === undefined) return null;

  return (
    <details className="request-extras" onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary>Manage audio chapters</summary>
      {open ? <ChapterFiles publicationId={publicationId} /> : null}
    </details>
  );
}

function ChapterFiles({ publicationId }: { publicationId: string }) {
  const { api, keys } = useServices();
  const client = useQueryClient();
  const fileId = useId();
  const [asset, setAsset] = useState("");
  const [savedFile, setSavedFile] = useState<string | null>(null);
  const prefix = `/library/${encodeURIComponent(publicationId)}/audio_chapters`;
  const queryKey = [...keys.root, "audio-chapters", publicationId, asset] as const;
  const query = useQuery({
    queryKey,
    staleTime: Infinity,
    queryFn: ({ signal }) => api.request({
      path: asset ? `${prefix}?asset_id=${encodeURIComponent(asset)}` : prefix,
      schema: chapterList,
      signal,
      account: (answer) => answer.account,
    }),
  });
  if (query.isPending) return <Loading label="Loading chapters…" />;
  if (query.isError) return <ErrorPanel error={query.error} onRetry={() => void query.refetch()} />;
  const { editor, files } = query.data;

  return (
    <div className="request-extras-fields">
      {files.length > 1 ? (
        <div className="field">
          <label htmlFor={fileId}>Audio file</label>
          <select id={fileId} value={editor?.asset_id ?? asset} onChange={(event) => {
            const selected = event.currentTarget.value;
            setAsset(selected === files[0]?.id ? "" : selected);
            setSavedFile(null);
          }}>
            {files.map((file) => <option key={file.id} value={file.id}>{file.filename}</option>)}
          </select>
        </div>
      ) : null}
      {editor && editor.duration_seconds !== null ? (
        <ChapterForm
          key={editor.revision}
          editor={editor}
          path={`${prefix}/${encodeURIComponent(editor.asset_id)}`}
          matchable={files.length === 1}
          onSave={(saved) => {
            client.setQueryData<z.infer<typeof chapterList>>(queryKey, { ...query.data, editor: saved });
            setSavedFile(saved.asset_id);
          }}
          onRefresh={() => void query.refetch()}
        />
      ) : <p role="status">Chapter timing is unavailable for this audio file.</p>}
      {savedFile && savedFile === editor?.asset_id ? <p role="status">Chapters saved.</p> : null}
    </div>
  );
}

function ChapterForm({ editor, path, matchable, onSave, onRefresh }: {
  editor: Editor;
  path: string;
  matchable: boolean;
  onSave: (editor: Editor) => void;
  onRefresh: () => void;
}) {
  const { api } = useServices();
  const identifier = useId();
  const [draft, setDraft] = useState(editor.chapters);
  const [asin, setAsin] = useState(editor.asin ?? "");
  const [region, setRegion] = useState("us");
  const [importText, setImportText] = useState("");
  const [importError, setImportError] = useState(false);
  const [matchStatus, setMatchStatus] = useState("");
  const changed = JSON.stringify(draft) !== JSON.stringify(editor.chapters);
  const match = useMutation({
    mutationFn: () => api.request({
      path: `${path}/match`,
      method: "POST",
      body: { revision: editor.revision, asin: asin.trim().toUpperCase(), region },
      schema: matchAnswer,
      account: (answer) => answer.account,
    }),
    onSuccess: (answer) => {
      if (answer.revision !== editor.revision) return;
      const count = answer.chapters.filter((chapter, index) => chapter.title !== editor.chapters[index]?.title).length;
      setDraft(answer.chapters);
      setMatchStatus(count === 0 ? "No additional names matched this file's chapters." : `${count} chapter ${count === 1 ? "name" : "names"} matched. Review ${count === 1 ? "it" : "them"} before saving.`);
    },
  });
  const save = useMutation({
    mutationFn: (chapters: Chapter[] | null) => api.request({
      path,
      method: "PUT",
      body: { revision: editor.revision, chapters },
      schema: editorAnswer,
      account: (answer) => answer.account,
    }),
    onSuccess: (answer) => {
      onSave(answer.editor);
    },
  });
  const pending = match.isPending || save.isPending;
  const error = save.error ?? match.error;

  function importChapters() {
    try {
      const parsed = chaptersSchema.min(1).parse(JSON.parse(importText));
      setDraft(parsed);
      setImportError(false);
      setImportText("");
    } catch {
      setImportError(true);
    }
  }

  return (
    <>
      {matchable && editor.chapters.length > 0 ? (
        <div className="request-extras-fields">
          <div className="field">
            <label htmlFor={`${identifier}-asin`}>Audible ID</label>
            <input id={`${identifier}-asin`} type="text" autoCapitalize="characters" spellCheck={false} maxLength={10} value={asin} onChange={(event) => setAsin(event.currentTarget.value)} />
          </div>
          <div className="field">
            <label htmlFor={`${identifier}-market`}>Audible marketplace</label>
            <select id={`${identifier}-market`} value={region} onChange={(event) => setRegion(event.currentTarget.value)}>
              {marketplaces.map(([value, label]) => <option key={value} value={value}>{label}</option>)}
            </select>
          </div>
          <button type="button" className="button" disabled={pending || changed || !/^[a-z0-9]{10}$/i.test(asin.trim())} onClick={() => match.mutate()}>
            {match.isPending ? "Matching chapter names…" : "Match chapter names"}
          </button>
          <p role="status">{matchStatus}</p>
        </div>
      ) : null}
      <form className="request-extras-fields" onSubmit={(event) => {
        event.preventDefault();
        if (changed && !pending) save.mutate(draft);
      }}>
        {draft.map((chapter, index) => (
          <div className="field" key={chapter.start_seconds}>
            <label htmlFor={`${identifier}-chapter-${index}`}>
              Chapter {index + 1} · {clockTime(chapter.start_seconds)} · {clockTime(chapter.end_seconds - chapter.start_seconds)} long
            </label>
            <input
              id={`${identifier}-chapter-${index}`}
              value={chapter.title ?? ""}
              disabled={pending}
              maxLength={320}
              onChange={(event) => setDraft(draft.map((row, i) => i === index ? { ...row, title: event.currentTarget.value || null } : row))}
            />
          </div>
        ))}
        <details>
          <summary>Import chapter list</summary>
          <div className="field">
            <label htmlFor={`${identifier}-import`}>Chapter list (JSON)</label>
            <p id={`${identifier}-import-hint`} className="field-hint">Use a list of objects with title, start_seconds, and end_seconds for this file.</p>
            <textarea id={`${identifier}-import`} rows={5} maxLength={200000} aria-describedby={`${identifier}-import-hint`} value={importText} onChange={(event) => setImportText(event.currentTarget.value)} />
            <button type="button" className="button" disabled={pending || importText.trim() === ""} onClick={importChapters}>Preview imported chapters</button>
            {importError ? <p role="alert">Enter a valid chapter list with titles and times in seconds.</p> : null}
          </div>
        </details>
        <div className="state-actions">
          <button type="submit" className="button button--primary" disabled={pending || !changed}>{save.isPending ? "Saving…" : "Save chapters"}</button>
          {changed ? <button type="button" className="button" disabled={pending} onClick={() => { setDraft(editor.chapters); setMatchStatus(""); }}>Discard edits</button> : null}
          {editor.custom ? <button type="button" className="button" disabled={pending} onClick={() => save.mutate(null)}>Restore file chapters</button> : null}
        </div>
        {error ? (
          <div role="alert">
            <p>{error.message}</p>
            {failureKind(error) === "conflict" ? <button type="button" className="button" onClick={onRefresh}>Reload chapter list</button> : null}
          </div>
        ) : null}
      </form>
    </>
  );
}
