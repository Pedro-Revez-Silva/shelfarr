import { expect, test } from "bun:test";
import { act, fireEvent, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { ACCOUNT, detail, renderApp, session, standardServer } from "./helpers";

test("an administrator reviews chapter names before saving the local timeline", async () => {
  const chapter = { title: "Chapter 1", start_seconds: 0, end_seconds: 37.5 };
  const named = { ...chapter, title: "Introduction" };
  const editor = { asset_id: "track", revision: "original", duration_seconds: 37.5, chapters: [chapter], asin: "B000123456", custom: false };
  const saved = { ...editor, revision: "saved", chapters: [named], custom: true };
  const server = standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session({ admin: { url: "/sub/admin" } }) }))
    .on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({
      action: "listen", management: { file_location: "/library/book.m4a", attention: null },
    }) } }))
    .on("GET", /\/library\/7\/audio_chapters$/, () => ({ body: {
      account: ACCOUNT, files: [{ id: editor.asset_id, filename: "book.m4a" }], editor,
    } }))
    .on("POST", /\/audio_chapters\/track\/match$/, () => ({ body: {
      account: ACCOUNT, revision: editor.revision, chapters: [named],
    } }))
    .on("PUT", /\/audio_chapters\/track$/, () => ({ body: { account: ACCOUNT, editor: saved } }));
  renderApp({ server, url: "/sub/preview/library/7", csrf: "test-csrf" });
  const disclosure = (await screen.findByText("Manage audio chapters")).closest("details")!;
  expect(server.requests.some((request) => request.path.includes("audio_chapters"))).toBe(false);
  act(() => {
    disclosure.open = true;
    fireEvent(disclosure, new Event("toggle"));
  });
  const user = userEvent.setup();
  const name = await screen.findByRole<HTMLInputElement>("textbox", { name: "Chapter 1 · 0:00 · 0:37 long" });
  expect(name.value).toBe(chapter.title);

  await user.click(screen.getByRole("button", { name: "Match chapter names" }));
  await screen.findByText("1 chapter name matched. Review it before saving.");
  expect(name.value).toBe(named.title);
  expect(server.requests.filter((request) => request.method === "PUT")).toHaveLength(0);
  await user.click(screen.getByRole("button", { name: "Save chapters" }));
  await screen.findByText("Chapters saved.");
  expect(server.requests.filter((request) => request.method === "PUT").map((request) => request.body)).toEqual([
    { revision: editor.revision, chapters: [named] },
  ]);
});
