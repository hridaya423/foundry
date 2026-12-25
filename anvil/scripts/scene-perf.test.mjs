import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as THREE from "three";
import { createTileGeometry, TILE_BEVEL_SEGMENTS } from "../app/foundry/tile-geometry.ts";
import { createChalkMaterial } from "../app/foundry/tile-material.ts";
import { createFlightPath, tilePose } from "../app/foundry/tile-motion.ts";
import { activeInstanceLimit, createDatasetWriter } from "../app/foundry/story/shelf-scene.ts";
import { createShelfTiles, introProgress, writeShelfPose } from "../app/foundry/story/shelf-motion.ts";
import { writeClipboardTilePose } from "../app/foundry/story/clipboard-motion.ts";
import { toolExamples, toolsEnter, toolTargets, toolTileCount, writeToolsTilePose } from "../app/foundry/story/tools-motion.ts";
import { memorySettled, memoryStart, memoryTargets, memoryTileCount, writeMemoryTilePose } from "../app/foundry/story/memory-motion.ts";
import { downloadPoints, downloadSettled, downloadStart, storyEnd, writeDownloadTilePose } from "../app/foundry/story/download-motion.ts";
import { methodologyFigureTargets } from "../app/foundry/methodology-figure.ts";

const layoutJsonPath = new URL("../public/assets/foundry/tile-layout.json", import.meta.url);
const layoutBytes = readFileSync(layoutJsonPath);
const tiles = JSON.parse(layoutBytes.toString("utf8"));

const squareTile = {
  id: "shelf-square", full: true, row: 0, column: 0,
  x: 0, y: 0, width: 24, height: 24,
  polygons: [[[-12, -12], [12, -12], [12, 12], [-12, 12], [-12, -12]]],
};

function triangleCount(geometry) {
  return geometry.index ? geometry.index.count / 3 : geometry.getAttribute("position").count / 3;
}

test("tile-layout.json keeps schema integrity and compact 1-decimal precision", () => {
  assert.equal(tiles.length, 461);
  assert.equal(tiles.filter((tile) => tile.full).length, 272);
  assert.equal(tiles.filter((tile) => !tile.full).length, 189);
  assert.equal(tiles.filter((tile) => tile.order !== undefined).length, 32);
  assert.ok(layoutBytes.length < 105_000, `expected compacted JSON < 105 KB, got ${layoutBytes.length}`);

  for (const tile of tiles) {
    assert.equal(typeof tile.id, "string");
    assert.equal(typeof tile.letter, "string");
    assert.equal(typeof tile.row, "number");
    assert.equal(typeof tile.column, "number");
    for (const field of ["x", "y", "width", "height", "area"]) {
      assert.ok(Number.isFinite(tile[field]), `${tile.id}.${field} must be finite`);
      assert.equal(tile[field], +tile[field].toFixed(1), `${tile.id}.${field} should be rounded to 1 decimal`);
    }
    assert.ok(Array.isArray(tile.polygons) && tile.polygons.length > 0);
    for (const ring of tile.polygons) {
      assert.ok(ring.length >= 4, `${tile.id} ring too short`);
      assert.deepEqual(ring[0], ring.at(-1), `${tile.id} ring must be closed`);
      for (let i = 0; i < ring.length; i++) {
        const [x, y] = ring[i];
        assert.equal(x, +x.toFixed(1));
        assert.equal(y, +y.toFixed(1));
        if (i > 0) {
          assert.ok(x !== ring[i - 1][0] || y !== ring[i - 1][1], `${tile.id} has duplicate consecutive vertex`);
        }
      }
    }
  }
});

test("createTileGeometry lowers bevelSegments and stays within triangle budget with valid attributes", () => {
  assert.equal(TILE_BEVEL_SEGMENTS, 3);
  const square = createTileGeometry(squareTile);
  const squareTris = triangleCount(square);
  assert.equal(squareTris, 60);
  square.dispose();

  let partialTris = 0;
  for (const tile of tiles.filter((item) => !item.full)) {
    const geometry = createTileGeometry(tile);
    const position = geometry.getAttribute("position");
    const normal = geometry.getAttribute("normal");
    const uv = geometry.getAttribute("uv");
    assert.ok(position.count > 0 && normal.count === position.count && uv.count === position.count);
    for (let i = 0; i < position.array.length; i++) {
      assert.ok(Number.isFinite(position.array[i]), `${tile.id} non-finite position`);
      assert.ok(Number.isFinite(normal.array[i]), `${tile.id} non-finite normal`);
    }
    partialTris += triangleCount(geometry);
    geometry.dispose();
  }
  assert.ok(partialTris < 19_000, `expected partial tris < 19,000, got ${partialTris}`);
  assert.ok(432 * squareTris + partialTris < 45_000, `expected peak tris < 45,000, got ${432 * squareTris + partialTris}`);
});

test("createChalkMaterial matches Vector3 reference bytes exactly", () => {
  const { material, normalMap, roughnessMap } = createChalkMaterial();
  const resolution = 128;
  const actualNormals = normalMap.image.data;
  const actualRoughness = roughnessMap.image.data;
  assert.equal(actualNormals.length, resolution * resolution * 4);
  assert.equal(actualRoughness.length, resolution * resolution * 4);

  const expectedNormals = new Uint8Array(resolution * resolution * 4);
  const expectedRoughness = new Uint8Array(resolution * resolution * 4);
  for (let y = 0; y < resolution; y++) {
    for (let x = 0; x < resolution; x++) {
      const u = ((x + 0.5) / resolution - 0.5) * 2;
      const v = ((y + 0.5) / resolution - 0.5) * 2;
      const dx = -0.2 * u * (1 - v * v);
      const dy = -0.2 * v * (1 - u * u);
      const normal = new THREE.Vector3(-dx, -dy, 1).normalize();
      const index = (y * resolution + x) * 4;
      expectedNormals.set(
        [
          (normal.x * 0.5 + 0.5) * 255,
          (normal.y * 0.5 + 0.5) * 255,
          (normal.z * 0.5 + 0.5) * 255,
          255,
        ],
        index,
      );
      const grain = Math.sin(x * 127.1 + y * 311.7) * 43758.5453;
      const value = 235 + (grain - Math.floor(grain)) * 20;
      expectedRoughness.set([value, value, value, 255], index);
    }
  }
  assert.deepEqual(actualNormals, expectedNormals);
  assert.deepEqual(actualRoughness, expectedRoughness);
  material.dispose();
  normalMap.dispose();
  roughnessMap.dispose();
});

test("activeInstanceLimit scales down per phase and never drops any visible tile", () => {
  const inventory = createShelfTiles(tiles);
  const backgroundIndices = inventory.flatMap(({ cell }, index) => cell.kind === "image" && !cell.subject ? [index] : []);
  const carried = Array.from({ length: 48 }, (_, index) => backgroundIndices[Math.floor(index * backgroundIndices.length / 48)]);
  const ribbonIndices = inventory.map((_, index) => carried.indexOf(index));
  const capacity = Math.max(inventory.length, toolTileCount, memoryTileCount);
  const layout = {
    width: 1280,
    height: 720,
    wordmark: { x: 0, y: 0, width: 1280, height: 390 },
    palette: { x: 640, y: 360, width: 520, height: 340 },
    gate: { x: 640, y: 360, width: 520, height: 52 },
    file: { x: 180, y: 340, width: 154, height: 180 },
    image: { x: 740, y: 220, width: 448, height: 392 },
  };
  const path = createFlightPath({ paletteX: 966, paletteY: 572 }, tiles);
  const toolPoints = toolExamples.map((_, index) => toolTargets(1280, 720, index));
  const memoryPoints = memoryTargets(1280, 720);
  const desktopClosing = downloadPoints(1280, 720);
  const mobileClosing = downloadPoints(390, 844);
  const figurePoints = methodologyFigureTargets(1280);

  assert.equal(activeInstanceLimit(0, 0, inventory.length, 432, 432, 1, memoryPoints.length, desktopClosing.length, figurePoints.length), 272);
  assert.equal(activeInstanceLimit(1.3, 0, inventory.length, 432, 432, 1, memoryPoints.length, desktopClosing.length, figurePoints.length), 272);
  assert.equal(activeInstanceLimit(toolsEnter + 0.3, 0, inventory.length, toolPoints[1].length, toolPoints[0].length, 1, memoryPoints.length, desktopClosing.length, figurePoints.length), 116);
  assert.equal(activeInstanceLimit(memorySettled, 0, inventory.length, 432, 432, 1, memoryPoints.length, desktopClosing.length, figurePoints.length), 42);
  assert.equal(activeInstanceLimit(downloadSettled + 0.05, 0, inventory.length, 432, 432, 1, memoryPoints.length, desktopClosing.length, figurePoints.length), 21);
  assert.equal(activeInstanceLimit(downloadSettled + 0.05, 0, inventory.length, 432, 432, 1, memoryPoints.length, mobileClosing.length, figurePoints.length), 15);

  const pose = { x: 0, y: 0, z: 0, rx: 0, ry: 0, rz: 0, sx: 1, sy: 1, color: 0 };
  const samples = [
    0, 0.25, 0.5, 0.84, 1.0, 1.3, toolsEnter, toolsEnter + 0.02, toolsEnter + 0.08, toolsEnter + 0.16,
    2.0, memoryStart, memoryStart + 0.04, memorySettled, downloadStart, downloadStart + 0.1, downloadStart + 0.2, storyEnd,
  ];
  for (const progress of samples) {
    for (const [toolSelection, toolPrevious, toolTransition] of [[0, 0, 1], [1, 0, 0.5], [1, 0, 1], [5, 4, 0.4]]) {
      for (const departure of [0, 0.4, 1]) {
        const limit = Math.min(
          capacity,
          activeInstanceLimit(
            progress,
            departure,
            inventory.length,
            toolPoints[toolSelection].length,
            toolPoints[toolPrevious].length,
            toolTransition,
            memoryPoints.length,
            desktopClosing.length,
            figurePoints.length,
          ),
        );
        const intro = introProgress(progress);
        for (let index = limit; index < capacity; index++) {
          const original = index < inventory.length;
          const sourceIndex = index % inventory.length;
          const entry = inventory[sourceIndex];
          writeShelfPose(pose, entry, tilePose(entry.tile, intro, path), Math.min(progress, ribbonIndices[sourceIndex] >= 0 ? 0.875 : 1), layout);
          writeClipboardTilePose(pose, ribbonIndices[sourceIndex], Math.min(progress, toolsEnter), layout, 2);
          if (!original) pose.sx = pose.sy = 0;
          writeToolsTilePose(pose, index, Math.min(progress, memoryStart), layout, toolSelection, 0.7, toolPoints[toolSelection], toolPoints[toolPrevious], toolTransition);
          writeMemoryTilePose(pose, index, Math.min(progress, downloadStart), memoryPoints);
          if (departure > 0) {
            const target = figurePoints[index];
            if (target && memoryPoints[index]?.accent) {
              pose.sx += (target.size / 24 - pose.sx) * departure;
              pose.sy += (target.size / 24 - pose.sy) * departure;
            } else {
              pose.sx *= 1 - Math.min(1, departure * 2);
              pose.sy *= 1 - Math.min(1, departure * 2);
            }
          }
          writeDownloadTilePose(pose, index, progress, layout, desktopClosing);
          assert.ok(
            pose.sx <= 1e-5 || pose.sy <= 1e-5,
            `tile ${index} visible past limit ${limit} at progress=${progress} tool=${toolSelection}/${toolPrevious}@${toolTransition} dep=${departure} (sx=${pose.sx}, sy=${pose.sy})`,
          );
        }
      }
    }
  }
});

test("createDatasetWriter skips redundant DOM writes across steady frames", () => {
  let writes = 0;
  const store = {};
  const dataset = new Proxy(store, {
    set(target, prop, value) {
      writes++;
      target[prop] = value;
      return true;
    },
  });
  const write = createDatasetWriter(dataset);
  for (let frame = 1; frame <= 300; frame++) {
    write("progress", "1.3000");
    write("drawCalls", "1");
    write("triangles", "2880");
    write("frames", String(frame));
    write("tiles", "48");
  }
  assert.equal(writes, 304);
  assert.equal(store.progress, "1.3000");
  assert.equal(store.drawCalls, "1");
  assert.equal(store.triangles, "2880");
  assert.equal(store.frames, "300");
  assert.equal(store.tiles, "48");
});

test("coast.jpg is resized to 660x660 and optimized below 65 KB", () => {
  const bytes = readFileSync(new URL("../public/assets/foundry/story/coast.jpg", import.meta.url));
  assert.ok(bytes.length < 65_000, `expected coast.jpg < 65 KB, got ${bytes.length}`);
  assert.equal(bytes[0], 0xff);
  assert.equal(bytes[1], 0xd8);
  let width = 0;
  let height = 0;
  for (let i = 2; i < bytes.length - 9; ) {
    if (bytes[i] !== 0xff) break;
    const marker = bytes[i + 1];
    const length = bytes.readUInt16BE(i + 2);
    if (marker === 0xc0 || marker === 0xc2) {
      height = bytes.readUInt16BE(i + 5);
      width = bytes.readUInt16BE(i + 7);
      break;
    }
    i += 2 + length;
  }
  assert.equal(width, 660);
  assert.equal(height, 660);
});
