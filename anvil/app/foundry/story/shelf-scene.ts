import * as THREE from "three";
import { RoomEnvironment } from "three/addons/environments/RoomEnvironment.js";
import { mergeGeometries } from "three/addons/utils/BufferGeometryUtils.js";
import { createTileGeometry } from "../tile-geometry";
import { color } from "../tokens";
import { createChalkMaterial } from "../tile-material";
import { createFlightPath, tilePose, type Tile } from "../tile-motion";
import { writeClipboardTilePose } from "./clipboard-motion";
import { downloadPoints, downloadStart, writeDownloadTilePose } from "./download-motion";
import { methodologyFigureTargets } from "../methodology-figure";
import { memorySettled, memoryStart, memoryTargets, memoryTileCount, writeMemoryTilePose } from "./memory-motion";
import { toolExamples, toolsEnter, toolTargets, toolTileCount, writeToolsTilePose } from "./tools-motion";
import { createShelfTiles, phase, heroLift, introProgress, writePeelExitPose, writeShelfPose, type ShelfLayout, type ShelfPose } from "./shelf-motion";

const yieldToMain = () => new Promise((resolve) => setTimeout(resolve, 0));

export type SceneDatasetKey = "progress" | "drawCalls" | "triangles" | "frames" | "tiles";

export function createDatasetWriter(dataset: Partial<Record<SceneDatasetKey, string>>) {
  const cache: Partial<Record<SceneDatasetKey, string>> = {};
  return (key: SceneDatasetKey, value: string) => {
    if (cache[key] === value) return false;
    cache[key] = value;
    dataset[key] = value;
    return true;
  };
}

export function activeInstanceLimit(
  progress: number,
  departure: number,
  inventoryLength: number,
  toolSelectionLength: number,
  toolPreviousLength: number,
  toolTransition: number,
  memoryLength: number,
  downloadLength: number,
  figureLength: number,
): number {
  if (progress <= toolsEnter) {
    return departure > 0 ? Math.max(inventoryLength, figureLength) : inventoryLength;
  }
  if (progress <= memoryStart) {
    const linear = phase(progress, toolsEnter, toolsEnter + .16);
    if (linear < 1 && 1 - phase(linear, 0, .35) > 0) {
      return Math.max(inventoryLength, toolSelectionLength, toolPreviousLength);
    }
    const maxTool = toolTransition < 1 ? Math.max(toolSelectionLength, toolPreviousLength) : toolSelectionLength;
    return departure > 0 ? Math.max(maxTool, figureLength) : maxTool;
  }
  if (progress <= downloadStart) {
    const settle = phase(progress, memoryStart, memorySettled);
    if (1 - phase(settle, 0, .35) > 0) {
      const maxTool = toolTransition < 1 ? Math.max(toolSelectionLength, toolPreviousLength) : toolSelectionLength;
      return Math.max(memoryLength, maxTool, departure > 0 ? figureLength : 0);
    }
    return departure > 0 ? Math.max(memoryLength, figureLength) : memoryLength;
  }
  const settle = phase(progress, downloadStart, downloadStart + .2);
  if (settle < 1) {
    return Math.max(memoryLength, downloadLength, departure > 0 ? figureLength : 0);
  }
  return downloadLength;
}

export async function createShelfScene(canvas: HTMLCanvasElement, tiles: Tile[]) {
  const renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true, powerPreference: "low-power" });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
  renderer.setClearColor(0x0f0d0c, 0);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  const scene = new THREE.Scene();
  const camera = new THREE.OrthographicCamera(0, 1280, 0, -720, 0.1, 4000);
  camera.position.z = 1800;
  await yieldToMain();
  const pmrem = new THREE.PMREMGenerator(renderer);
  const room = new RoomEnvironment();
  const environment = pmrem.fromScene(room, 0.04);
  scene.environment = environment.texture;
  scene.environmentIntensity = 0.35;
  room.dispose();
  pmrem.dispose();
  await yieldToMain();
  scene.add(new THREE.AmbientLight(0xffffff, 0.7));
  const key = new THREE.DirectionalLight(0xfffaf4, 2.2);
  key.position.set(-300, 500, 1600);
  key.target.position.set(640, -360, 0);
  scene.add(key, key.target);
  const { material, normalMap, roughnessMap } = createChalkMaterial();
  const tileMaterial = material.clone();
  tileMaterial.onBeforeCompile = (shader) => {
    shader.vertexShader = `attribute vec3 tileFace; varying vec3 vTileFace; varying float vFront;\n${shader.vertexShader}`;
    shader.vertexShader = shader.vertexShader.replace("#include <begin_vertex>", "#include <begin_vertex>\nvTileFace = tileFace; vFront = step(-0.5, position.z);");
    shader.fragmentShader = `varying vec3 vTileFace; varying float vFront;\n${shader.fragmentShader}`;
    shader.fragmentShader = shader.fragmentShader.replace("#include <color_fragment>", "diffuseColor.rgb *= mix(vColor.rgb, vTileFace, vFront);");
  };
  tileMaterial.customProgramCacheKey = () => "foundry-shelf-face";
  const chalk = new THREE.Color(color.chalk);
  const side = new THREE.Color(color["orange-side"]);
  const paint = (geometry: THREE.BufferGeometry, face: THREE.Color) => {
    const position = geometry.getAttribute("position");
    const colors = new Float32Array(position.count * 3);
    for (let i = 0; i < position.count; i++) {
      const current = position.getZ(i) > -0.5 ? face : side;
      const offset = i * 3;
      colors[offset] = current.r;
      colors[offset + 1] = current.g;
      colors[offset + 2] = current.b;
    }
    geometry.setAttribute("color", new THREE.BufferAttribute(colors, 3));
  };
  const square = createTileGeometry({
    id: "shelf-square", full: true, row: 0, column: 0,
    x: 0, y: 0, width: 24, height: 24,
    polygons: [[[-12, -12], [12, -12], [12, 12], [-12, 12], [-12, -12]]],
  });
  paint(square, chalk);
  const inventory = createShelfTiles(tiles);
  const backgroundIndices = inventory.flatMap(({ cell }, index) => cell.kind === "image" && !cell.subject ? [index] : []);
  const carried = Array.from({ length: 48 }, (_, index) => backgroundIndices[Math.floor(index * backgroundIndices.length / 48)]);
  const ribbonIndices = inventory.map((_, index) => carried.indexOf(index));
  const capacity = Math.max(inventory.length, toolTileCount, memoryTileCount);
  const faceColors = new THREE.InstancedBufferAttribute(new Float32Array(capacity * 3), 3);
  faceColors.setUsage(THREE.DynamicDrawUsage);
  square.setAttribute("tileFace", faceColors);
  const instances = new THREE.InstancedMesh(square, tileMaterial, capacity);
  instances.instanceMatrix.setUsage(THREE.DynamicDrawUsage);
  instances.frustumCulled = false;
  scene.add(instances);
  const partials = new THREE.Group();
  const parts: THREE.BufferGeometry[] = [];
  const loose: { tile: Tile; mesh: THREE.Mesh }[] = [];
  const geometries: THREE.BufferGeometry[] = [square];
  let slice = performance.now();
  for (const tile of tiles.filter((item) => !item.full)) {
    if (performance.now() - slice > 8) {
      await yieldToMain();
      slice = performance.now();
    }
    const geometry = createTileGeometry(tile);
    const face = chalk.clone().multiplyScalar((1.04 - tile.x / 1672 * 0.32) * (0.99 + Math.sin(tile.x * 0.8 + tile.y * 0.7) * 0.01));
    paint(geometry, face);
    if (tile.order !== undefined) {
      const mesh = new THREE.Mesh(geometry, material);
      scene.add(mesh);
      loose.push({ tile, mesh });
      geometries.push(geometry);
    } else {
      geometry.translate(tile.x, -tile.y, 0);
      parts.push(geometry);
    }
  }
  await yieldToMain();
  const merged = mergeGeometries(parts);
  parts.forEach((geometry) => geometry.dispose());
  if (merged) {
    geometries.push(merged);
    const contours = new THREE.Mesh(merged, material);
    partials.add(contours);
  }
  scene.add(partials);
  const object = new THREE.Object3D();
  const face = new THREE.Color();
  const toolFace = new THREE.Color();
  const colors = inventory.map((entry) => new THREE.Color(entry.cell.color));
  const sourceColors = inventory.map(({ tile }) => chalk.clone().multiplyScalar((1.04 - tile.x / 1672 * 0.32) * (0.99 + Math.sin(tile.x * 0.8 + tile.y * 0.7) * 0.01)));
  const pose: ShelfPose = { x: 0, y: 0, z: 0, rx: 0, ry: 0, rz: 0, sx: 1, sy: 1, color: 0 };
  let path = createFlightPath({ paletteX: 966, paletteY: 572 }, tiles);
  let layout: ShelfLayout;
  let draws = 0;
  const writeDataset = createDatasetWriter(canvas.dataset);
  let toolPoints: ReturnType<typeof toolTargets>[];
  let memoryPoints: ReturnType<typeof memoryTargets>;
  let closingPoints: ReturnType<typeof downloadPoints>;
  let figurePoints: ReturnType<typeof methodologyFigureTargets>;
  const orange = new THREE.Color(color["orange-mid"]);

  return {
    resize(next: ShelfLayout) {
      layout = next;
      renderer.setSize(next.width, next.height, false);
      camera.right = next.width;
      camera.bottom = -next.height;
      camera.updateProjectionMatrix();
      toolPoints = toolExamples.map((_, index) => toolTargets(next.width, next.height, index));
      memoryPoints = memoryTargets(next.width, next.height);
      closingPoints = downloadPoints(next.width, next.height);
      figurePoints = methodologyFigureTargets(next.width);
      const scale = next.wordmark.width / 1672;
      path = createFlightPath({
        paletteX: (next.palette.x - next.wordmark.x) / scale,
        paletteY: (next.palette.y - next.wordmark.y) / scale,
      }, tiles);
    },
    compile() {
      return renderer.compileAsync(scene, camera);
    },
    render(progress: number, departure: number, clipboardBelt: number, toolSelection: number, toolReveal: number, toolTransition: number, toolPrevious: number) {
      const intro = introProgress(progress);
      const scale = layout.wordmark.width / 1672;
      const lift = heroLift(progress, layout.height);
      const currentToolPoints = toolPoints[toolSelection];
      const previousToolPoints = toolPoints[toolPrevious];
      const limit = Math.min(
        capacity,
        activeInstanceLimit(
          progress,
          departure,
          inventory.length,
          currentToolPoints.length,
          previousToolPoints.length,
          toolTransition,
          memoryPoints.length,
          closingPoints.length,
          figurePoints.length,
        ),
      );
      let activeCount = 0;
      for (let index = 0; index < limit; index++) {
        const original = index < inventory.length;
        const sourceIndex = index % inventory.length;
        const entry = inventory[sourceIndex];
        writeShelfPose(pose, entry, tilePose(entry.tile, intro, path), Math.min(progress, ribbonIndices[sourceIndex] >= 0 ? .875 : 1), layout);
        writeClipboardTilePose(pose, ribbonIndices[sourceIndex], Math.min(progress, toolsEnter), layout, clipboardBelt);
        if (!original) pose.sx = pose.sy = 0;
        writeToolsTilePose(pose, index, Math.min(progress, memoryStart), layout, toolSelection, toolReveal, currentToolPoints, previousToolPoints, toolTransition);
        writeMemoryTilePose(pose, index, Math.min(progress, downloadStart), memoryPoints);
        if (departure > 0) {
          const target = figurePoints[index];
          if (target && memoryPoints[index]?.accent) {
            pose.x += (target.x - pose.x) * departure;
            pose.y += (target.y - pose.y) * departure;
            pose.z *= 1 - departure;
            pose.rx *= 1 - departure;
            pose.sx += (target.size / 24 - pose.sx) * departure;
            pose.sy += (target.size / 24 - pose.sy) * departure;
          } else {
            pose.sx *= 1 - Math.min(1, departure * 2);
            pose.sy *= 1 - Math.min(1, departure * 2);
          }
        }
        writeDownloadTilePose(pose, index, progress, layout, closingPoints);
        if (pose.sx <= 1e-5 || pose.sy <= 1e-5) continue;
        object.position.set(pose.x, -pose.y, pose.z);
        object.rotation.set(pose.rx, pose.ry, -pose.rz);
        object.scale.set(pose.sx, pose.sy, Math.min(pose.sx, pose.sy));
        object.updateMatrix();
        instances.setMatrixAt(activeCount, object.matrix);
        face.copy(sourceColors[sourceIndex]).lerp(colors[sourceIndex], pose.color);
        if (progress > toolsEnter) face.lerp(toolFace.copy(chalk).lerp(orange, pose.color), phase(progress, toolsEnter, toolsEnter + .16));
        if (progress > memoryStart) face.lerp(memoryPoints[index]?.accent ? orange : chalk, phase(progress, memoryStart, memorySettled));
        if (progress > downloadStart) face.lerp(chalk, phase(progress, downloadStart, downloadStart + .2));
        faceColors.setXYZ(activeCount, face.r, face.g, face.b);
        activeCount++;
      }
      instances.count = activeCount;
      if (activeCount > 0) {
        instances.instanceMatrix.clearUpdateRanges();
        instances.instanceMatrix.addUpdateRange(0, activeCount * 16);
        instances.instanceMatrix.needsUpdate = true;
        faceColors.clearUpdateRanges();
        faceColors.addUpdateRange(0, activeCount * 3);
        faceColors.needsUpdate = true;
      }
      partials.position.set(layout.wordmark.x, -layout.wordmark.y + lift, 0);
      partials.scale.setScalar(scale);
      partials.visible = progress < 0.44;
      for (const { tile, mesh } of loose) {
        mesh.visible = progress < 0.59;
        if (!mesh.visible) continue;
        writePeelExitPose(pose, tile, tilePose(tile, intro, path), progress, layout);
        mesh.position.set(pose.x, -pose.y, pose.z);
        mesh.rotation.set(pose.rx, pose.ry, -pose.rz);
        mesh.scale.set(pose.sx * 24 / tile.width, pose.sy * 24 / tile.height, Math.min(pose.sx, pose.sy));
      }
      renderer.render(scene, camera);
      writeDataset("progress", progress.toFixed(4));
      writeDataset("drawCalls", String(renderer.info.render.calls));
      writeDataset("triangles", String(renderer.info.render.triangles));
      writeDataset("frames", String(++draws));
      writeDataset("tiles", String(activeCount));
    },
    dispose() {
      geometries.forEach((geometry) => geometry.dispose());
      instances.dispose();
      material.dispose();
      tileMaterial.dispose();
      normalMap.dispose();
      roughnessMap.dispose();
      environment.dispose();
      renderer.dispose();
    },
  };
}
