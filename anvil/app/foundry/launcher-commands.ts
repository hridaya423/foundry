import { calculate } from "./calculate";
import { shelfStops } from "./story/shelf-motion";
import { toolStop } from "./story/tools-motion";

const commands = [
  { id: "clipboard", name: "Clipboard History", keywords: "copy paste history clip", target: { progress: 1.3, section: "#clipboard" } },
  { id: "convert", name: "Convert Image", keywords: "png heic jpg webp image file shelf background photo", target: { progress: shelfStops[1].progress, section: "#file-shelf" } },
  { id: "calculator", name: "Calculator", keywords: "math sum calc", target: { progress: toolStop(0), section: "#tools" } },
  { id: "translation", name: "Translate", keywords: "translation language french hello", target: { progress: toolStop(1), section: "#tools" } },
  { id: "snippets", name: "Snippets", keywords: "text expand keyword ;thx", target: { progress: toolStop(2), section: "#tools" } },
  { id: "video", name: "Download Video", keywords: "youtube link mp4 save video", target: { progress: toolStop(4), section: "#tools" } },
];

export function launcherResults(query: string) {
  const text = query.trim().toLowerCase();
  const answer = calculate(text);
  const results = commands.filter(({ id, name, keywords }) => answer !== null
    ? id === "calculator"
    : `${name} ${keywords}`.toLowerCase().includes(text));
  return { answer, results };
}
