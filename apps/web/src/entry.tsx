import { z } from "zod";
import { startEntry } from "./entry/start";

z.config({ jitless: true });

const container = document.getElementById("shelfarr-entry");
if (container) startEntry(container, document.getElementById("shelfarr-entry-data")?.textContent);
