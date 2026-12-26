/**
 * MCP server identity (name, title, and embedded icons) shared by both
 * the Streamable HTTP face and the stdio face.
 */
import type { Implementation } from "@modelcontextprotocol/sdk/types.js";

export const SERVER_NAME = "Hospital";
export const SERVER_TITLE = "Hospital";

export const HOSPITAL_ICON_SVG =
  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 96 96"><rect x="4" y="4" width="88" height="88" rx="20" fill="#0284C7"/><rect x="38.5" y="21" width="19" height="54" rx="3.5" fill="#FFFFFF"/><rect x="21" y="38.5" width="54" height="19" rx="3.5" fill="#FFFFFF"/></svg>';

export const HOSPITAL_ICON_PNG_BASE64 =
  "iVBORw0KGgoAAAANSUhEUgAAAGAAAABgCAYAAADimHc4AAACMUlEQVR42u2dQUrEQBBFQ04QPEGOkKPkCt6kFy6FHEFvEPACI24EN9G9EMGNuBHBfeyC3ulop1Od7mTeh780TP83U850QVVRIIQQQgtVXtw31sa6tx6sp515cGeTMza5hF5bd9bjDgP/z6M7e50i+Mr66gRDP2bJolor/Nb6g9B/WDJpY4fPu97j0xCr5BwI19sH1ZJE+GEQKDtbL0fuHy5BLnO7pO7zbUfn21FF6dlSKXK/cAlO1/UcAB2BqbubA2AkMP27ozm3mgQWx40PAENQ0Wx8APQEFc29D4Bsmilnlw/T9dP7FCr5W3lGTk0dHwDZvODHt69pqeQZOZ1pMwDOb54nLcmzADDT5u5VDYA8CwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAOIBkGtgOXyIb18+1QDIs0Jfh/ZV9ioApAul0UzJRXIWrc7aKgCWtBFzlZxpMwD2KgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAOA6moYMDRlakjTlacoDAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAGBgEwAYWeYLgKF9iYf2MbYy8dhKBrcmHtzK6OKUo4sZ3p14eDfj6/MYX88Ch5QLHFhhkniFCUt8VB22xIc1Vmpetl+SUrRy6WGVoZp1VhmyzDMs/DLGfmHK0Yplh4XOQd924i50ZqX58Xd9udZK819+MXcnenc0urPXRQ5yt6jG9ROGHQY+uLMZ71tNhBBC6A99AwSfr+CfEGacAAAAAElFTkSuQmCC";

export const HOSPITAL_ICON_PNG_BYTES = Uint8Array.from(
  atob(HOSPITAL_ICON_PNG_BASE64),
  (c) => c.charCodeAt(0),
);

export const HOSPITAL_ICON_SVG_DATA_URI =
  "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCA5NiA5NiI+PHJlY3QgeD0iNCIgeT0iNCIgd2lkdGg9Ijg4IiBoZWlnaHQ9Ijg4IiByeD0iMjAiIGZpbGw9IiMwMjg0QzciLz48cmVjdCB4PSIzOC41IiB5PSIyMSIgd2lkdGg9IjE5IiBoZWlnaHQ9IjU0IiByeD0iMy41IiBmaWxsPSIjRkZGRkZGIi8+PHJlY3QgeD0iMjEiIHk9IjM4LjUiIHdpZHRoPSI1NCIgaGVpZ2h0PSIxOSIgcng9IjMuNSIgZmlsbD0iI0ZGRkZGRiIvPjwvc3ZnPg==";

export const HOSPITAL_ICON_PNG_DATA_URI =
  `data:image/png;base64,${HOSPITAL_ICON_PNG_BASE64}`;

export function createServerInfo(version: string): Implementation {
  return {
    name: SERVER_NAME,
    title: SERVER_TITLE,
    version,
    icons: [
      {
        src: HOSPITAL_ICON_PNG_DATA_URI,
        mimeType: "image/png",
        sizes: ["96x96"],
      },
      {
        src: HOSPITAL_ICON_SVG_DATA_URI,
        mimeType: "image/svg+xml",
        sizes: ["any"],
      },
    ],
  };
}
