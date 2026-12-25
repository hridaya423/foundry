import Image from "next/image";
import Launcher, { toolIcon, type LauncherTarget } from "./launcher";
import { foundryDownloadUrl } from "../site";

export default function FoundryHeroContent({ onOpen, hideWordmark = false }: { onOpen: (target: LauncherTarget) => void; hideWordmark?: boolean }) {
  return (
    <>
      {hideWordmark ? (
        <div className="foundry-wordmark" role="img" aria-label="Foundry" />
      ) : (
        <Image className="foundry-wordmark" src="/assets/foundry/tiled-wordmark.svg" alt="Foundry" width={1672} height={510} preload unoptimized />
      )}
      <section className="foundry-copy" aria-labelledby="foundry-heading">
        <h1 id="foundry-heading">
          The app you never open.
          <br />
          Opens everything.
        </h1>
        <p>
          A free, open-source Mac launcher. Press <span className="foundry-shortcut"><kbd>⌘</kbd> <kbd>Space</kbd></span> to
          open apps, find files or paste a link you copied yesterday.
        </p>
        <div className="foundry-actions">
          <a href={foundryDownloadUrl} className="foundry-cta">{toolIcon("video")} Download for Mac</a>
          <span>Apple silicon<br />macOS 14 or later</span>
        </div>
      </section>
      <Launcher onOpen={onOpen} />
    </>
  );
}
