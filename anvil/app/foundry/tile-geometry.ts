import * as THREE from "three";
import { toCreasedNormals } from "three/addons/utils/BufferGeometryUtils.js";
import type { Tile } from "./tile-motion";

export const TILE_BEVEL_SEGMENTS = 3;

export function createTileGeometry(tile: Tile): THREE.BufferGeometry {
  const rings = tile.polygons.map((ring) =>
    ring.map((point) => new THREE.Vector2(point[0] - tile.x, tile.y - point[1])),
  );
  const shape = new THREE.Shape(rings[0]);
  shape.holes = rings.slice(1).map((ring) => new THREE.Path(ring));
  const outline = rings[0];
  const area = Math.abs(THREE.ShapeUtils.area(outline));
  let perimeter = 0;
  for (let i = 0; i < outline.length; i++) {
    const curr = outline[i];
    const next = outline[(i + 1) % outline.length];
    perimeter += Math.hypot(next.x - curr.x, next.y - curr.y);
  }
  let bevel = Math.min(1.7, area / perimeter * 0.65);
  const count = outline.length - 1;
  let signedArea2 = 0;
  for (let i = 0, prev = count - 1; i < count; prev = i++) {
    signedArea2 += outline[prev].x * outline[i].y - outline[i].x * outline[prev].y;
  }
  const winding = Math.sign(signedArea2);
  for (let i = 0; i < count; i++) {
    const px = outline[i].x;
    const py = outline[i].y;
    const prev = outline[(i + count - 1) % count];
    const next = outline[(i + 1) % count];
    let inX = px - prev.x;
    let inY = py - prev.y;
    const inLen = Math.hypot(inX, inY) || 1;
    inX /= inLen;
    inY /= inLen;
    let outX = next.x - px;
    let outY = next.y - py;
    const outLen = Math.hypot(outX, outY) || 1;
    outX /= outLen;
    outY /= outLen;
    const scale = winding / (1 + inX * outX + inY * outY);
    let dirX = (-inY - outY) * scale;
    let dirY = (inX + outX) * scale;
    const dirLen = Math.hypot(dirX, dirY);
    if (dirLen > Math.SQRT2) {
      const clamp = Math.SQRT2 / dirLen;
      dirX *= clamp;
      dirY *= clamp;
    }
    for (let j = 0; j < count; j++) {
      const pj = outline[j];
      const pNext = outline[(j + 1) % count];
      const edgeX = pNext.x - pj.x;
      const edgeY = pNext.y - pj.y;
      const cross = dirX * edgeY - dirY * edgeX;
      if (Math.abs(cross) < 1e-8) continue;
      const startX = pj.x - px;
      const startY = pj.y - py;
      const distance = (startX * edgeY - startY * edgeX) / cross;
      const along = (startX * dirY - startY * dirX) / cross;
      if (distance > 1e-5 && along >= 0 && along <= 1)
        bevel = Math.min(bevel, distance * 0.8);
    }
  }
  const extruded = new THREE.ExtrudeGeometry(shape, {
    depth: 8,
    bevelEnabled: true,
    bevelThickness: 1.7,
    bevelSize: bevel,
    bevelOffset: -bevel,
    bevelSegments: TILE_BEVEL_SEGMENTS,
    steps: 1,
    curveSegments: 1,
  });
  const geometry = toCreasedNormals(extruded, Math.PI / 3);
  extruded.dispose();
  geometry.translate(0, 0, -8);
  geometry.clearGroups();
  const position = geometry.getAttribute("position");
  const uv = geometry.getAttribute("uv");
  for (let i = 0; i < position.count; i++)
    uv.setXY(i, position.getX(i) / tile.width + 0.5, position.getY(i) / tile.height + 0.5);
  return geometry;
}
