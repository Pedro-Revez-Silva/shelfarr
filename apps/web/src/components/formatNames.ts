import type { BookFormat } from "../contract";

export const FORMAT_NAMES: Record<BookFormat["book_type"], string> = { ebook: "Ebook", audiobook: "Audiobook", comicbook: "Comic" };

export const STATE_TEXT: Record<BookFormat["state"], string> = {
  requestable: "not in library",
  requested: "requested",
  requested_by_someone: "requested by someone here",
  in_library: "in library",
};
