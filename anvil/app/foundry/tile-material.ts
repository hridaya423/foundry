import * as THREE from "three";

export function createChalkMaterial() {
  const resolution = 128;
  const surfaceNormals = new Uint8Array(resolution * resolution * 4);
  const roughness = new Uint8Array(resolution * resolution * 4);
  for (let y = 0; y < resolution; y++) {
    const v = ((y + 0.5) / resolution - 0.5) * 2;
    const oneMinusV2 = 1 - v * v;
    const rowOffset = y * resolution;
    for (let x = 0; x < resolution; x++) {
      const u = ((x + 0.5) / resolution - 0.5) * 2;
      const nx = 0.2 * u * oneMinusV2;
      const ny = 0.2 * v * (1 - u * u);
      const invLen = 1 / Math.sqrt(nx * nx + ny * ny + 1);
      const index = (rowOffset + x) * 4;
      surfaceNormals[index] = (nx * invLen * 0.5 + 0.5) * 255;
      surfaceNormals[index + 1] = (ny * invLen * 0.5 + 0.5) * 255;
      surfaceNormals[index + 2] = (invLen * 0.5 + 0.5) * 255;
      surfaceNormals[index + 3] = 255;
      const grain = Math.sin(x * 127.1 + y * 311.7) * 43758.5453;
      const value = 235 + (grain - Math.floor(grain)) * 20;
      roughness[index] = value;
      roughness[index + 1] = value;
      roughness[index + 2] = value;
      roughness[index + 3] = 255;
    }
  }
  const normalMap = new THREE.DataTexture(
    surfaceNormals,
    resolution,
    resolution,
  );
  const roughnessMap = new THREE.DataTexture(roughness, resolution, resolution);
  for (const texture of [normalMap, roughnessMap]) {
    texture.magFilter = THREE.LinearFilter;
    texture.minFilter = THREE.LinearMipmapLinearFilter;
    texture.generateMipmaps = true;
    texture.needsUpdate = true;
  }
  const material = new THREE.MeshPhysicalMaterial({
    vertexColors: true,
    roughness: 0.7,
    normalMap,
    normalScale: new THREE.Vector2(1, 1),
    roughnessMap,
    clearcoat: 0.12,
    clearcoatRoughness: 0.55,
    metalness: 0,
  });
  return { material, normalMap, roughnessMap };
}
