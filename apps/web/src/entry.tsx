import { createRoot } from "react-dom/client";
import { z } from "zod";
import { EntryPage, entrySchema } from "./entry/EntryPage";

z.config({ jitless: true });

const container = document.getElementById("shelfarr-entry");
if (container) {
  try {
    const data = entrySchema.parse(JSON.parse(document.getElementById("shelfarr-entry-data")?.textContent ?? ""));
    createRoot(container).render(<EntryPage data={data} />);
  } catch {
    const message = document.createElement("p");
    message.className = "form-error";
    message.setAttribute("role", "alert");
    message.textContent = "This page could not start. Reload to try again.";
    container.replaceChildren(message);
  }
}
