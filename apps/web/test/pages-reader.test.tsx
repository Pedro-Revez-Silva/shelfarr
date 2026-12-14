import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { PagesReader } from "../src/reader/PagesReader";
import { ReaderFrame } from "../src/reader/ReaderFrame";
import { createServices, ServicesProvider } from "../src/services";
import { boot } from "./helpers";
import { comic, server } from "./page-helpers";

const decode = HTMLImageElement.prototype.decode;
beforeEach(() => {
  HTMLImageElement.prototype.decode = () => Promise.resolve();
});
afterEach(() => {
  HTMLImageElement.prototype.decode = decode;
});

function renderComic(options: { savedElsewhere?: boolean } = {}) {
  const book = comic();
  const fake = server(book);
  const services = createServices({ boot, csrfToken: () => "token", fetcher: (async () => new Response(null, { status: 404 })) as unknown as typeof fetch });
  return render(
    <ServicesProvider services={services}>
      <ReaderFrame id="9" title="Harbor" author={null} layout="reading">
        <PagesReader asset={book.asset} start={null} savedElsewhere={options.savedElsewhere ?? false} pageEngine={undefined} record={() => undefined} registerPlace={() => undefined} fetcher={fake.fetcher} />
      </ReaderFrame>
    </ServicesProvider>,
  );
}

const location = () => document.querySelector(".epub-location")?.textContent;
const disabled = (name: string) => screen.getByRole("button", { name }).getAttribute("aria-disabled");

describe("the page reader shell", () => {
  test("opens a comic with page and zoom controls that stop at either end", async () => {
    renderComic();
    expect(location()).toBe("Opening…");
    await waitFor(() => expect(location()).toBe("Page 1 of 4"));
    expect(document.querySelector(".reader-notes")).toBeNull();
    expect((screen.getByLabelText("Page") as HTMLInputElement).max).toBe("4");
    expect(screen.getByText("of 4")).toBeTruthy();
    expect([disabled("Previous page"), disabled("Next page")]).toEqual(["true", "false"]);
    const zoom = screen.getByRole("group", { name: "Zoom" });
    expect([disabled("Zoom out"), disabled("Zoom in"), within(zoom).getByRole("button", { name: "Fit page" }).textContent]).toEqual(["true", "false", "Fit"]);
    for (const expected of ["150%", "225%", "338%", "400%"]) {
      await act(async () => fireEvent.click(screen.getByRole("button", { name: "Zoom in" })));
      await waitFor(() => expect(within(zoom).getByRole("button", { name: "Fit page" }).textContent).toBe(expected));
    }
    expect([disabled("Zoom out"), disabled("Zoom in")]).toEqual(["false", "true"]);
    fireEvent.change(screen.getByLabelText("Page"), { target: { value: "4" } });
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Go to page" })));
    await waitFor(() => expect(location()).toBe("Page 4 of 4"));
    expect([disabled("Previous page"), disabled("Next page")]).toEqual(["false", "true"]);
  });

  test("a saved place in another file is a note above the page", async () => {
    renderComic({ savedElsewhere: true });
    await waitFor(() => expect(location()).toBe("Page 1 of 4"));
    const notes = document.querySelector(".reader-notes") as HTMLElement;
    expect(within(notes).getByRole("note").textContent).toContain("opens at its first page");
    expect(within(notes).queryByRole("alert")).toBeNull();
  });
});
