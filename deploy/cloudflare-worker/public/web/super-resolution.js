const spatial = [
  [0.58454, 0.836428, 0.205333, -0.174306, -0.30781, -0.217893, 0.054583, 0.002249, 0.068949],
  [-0.0996, -0.055069, -0.251048, 0.406139, 0.87917, -0.214716, -0.036879, 0.20062, 0.048418],
  [-0.122558, 0.003367, -0.142407, -0.153275, 0.984098, 0.298049, -0.08423, 0.06168, -0.076572],
  [-0.099349, 0.242241, -0.126607, 0.159809, 0.866165, 0.049943, -0.077032, -0.246658, -0.137204],
  [-0.005917, 0.056769, 0.246899, -0.11739, -0.716837, 0.202665, 0.298884, 0.117684, 0.769276],
  [0.140419, 0.131591, -0.065758, -0.016726, -0.767218, 0.174517, -0.161544, -0.034381, 0.103677],
  [0.066775, -0.264402, 0.286113, -0.122879, 0.566068, -0.155067, -0.392822, -0.236455, -0.136424],
  [0.030642, -0.258951, -0.100857, -0.248553, 0.555185, -0.285366, 0.017998, -0.210973, 0.083696],
];
const spatialBias = [-0.565783, 0.248115, 0.224101, 0.195172, -0.382302, 0.176046, 0.154065, 0.256628];
const subpixel = [
  [1.162782, -0.038564, -0.235183, 0.479058, -0.519953, -0.105814, 0.000314, 0.372558],
  [1.083706, -0.41075, 0.279796, 0.32112, -0.087849, -0.101787, -0.1114, 0.414069],
  [-1.27159, 0.275973, -0.172302, -0.165631, -0.157134, -0.377732, 0.312608, 0.123456],
  [-1.289305, -0.034652, 0.414822, -0.293472, 0.296134, -0.176617, 0.153194, 0.270252],
];
const subpixelBias = [-0.108877, -0.096155, -0.007134, -0.087249];

export function enhancementScale(width, height, targetWidth, targetHeight) {
  if (Math.min(width, height) < 2 || width * height > 1280 * 720 || Math.max(width, height) > 1280) return 1;
  return targetWidth >= 1.5 * width && targetHeight >= 1.5 * height ? 2 : 1;
}

const vertexShader = `#version 300 es
void main() {
  gl_Position = vec4(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0, 0.0, 1.0);
}`;

function dotWeights(weights, inputs) {
  return `dot(vec4(${weights.join(",")}), ${inputs})`;
}

const fragmentShader = `#version 300 es
precision highp float;
precision highp int;
uniform sampler2D image;
out vec4 color;
const vec3 luma = vec3(0.2126, 0.7152, 0.0722);

float sampleLuma(ivec2 point, ivec2 size) {
  return dot(texelFetch(image, clamp(point, ivec2(0), size - 1), 0).rgb, luma);
}

void main() {
  ivec2 size = textureSize(image, 0);
  ivec2 pixel = ivec2(gl_FragCoord.x, float(size.y * 2) - gl_FragCoord.y);
  ivec2 center = pixel / 2;
  ${Array.from({ length: 9 }, (_, tap) => `float tap${tap} = sampleLuma(center + ivec2(${tap % 3 - 1}, ${Math.floor(tap / 3) - 1}), size);`).join("\n  ")}
  vec4 first = vec4(tap0, tap1, tap2, tap3);
  vec4 second = vec4(tap4, tap5, tap6, tap7);
  float low = min(min(min(first.x, first.y), min(first.z, first.w)), min(min(second.x, second.y), min(min(second.z, second.w), tap8)));
  float high = max(max(max(first.x, first.y), max(first.z, first.w)), max(max(second.x, second.y), max(max(second.z, second.w), tap8)));
  first -= 0.5;
  second -= 0.5;
  ${spatial.map((weights, unit) => `float unit${unit} = max(0.0, ${dotWeights(weights.slice(0, 4), "first")} + ${dotWeights(weights.slice(4, 8), "second")} + (${weights[8]}) * (tap8 - 0.5) + (${spatialBias[unit]}));`).join("\n  ")}
  vec4 hiddenFirst = vec4(unit0, unit1, unit2, unit3);
  vec4 hiddenSecond = vec4(unit4, unit5, unit6, unit7);
  int phase = (pixel.y % 2) * 2 + pixel.x % 2;
  float residual = 0.0;
  ${subpixel.map((weights, phase) => `if (phase == ${phase}) residual = ${dotWeights(weights.slice(0, 4), "hiddenFirst")} + ${dotWeights(weights.slice(4), "hiddenSecond")} + (${subpixelBias[phase]});`).join("\n  ")}
  vec3 baseline = texture(image, (vec2(pixel) + 0.5) / vec2(size * 2)).rgb;
  float brightness = dot(baseline, luma);
  float delta = clamp(brightness + clamp(residual, -0.16, 0.16), low, high) - brightness;
  color = vec4(clamp(baseline + delta, 0.0, 1.0), 1.0);
}`;

function compile(gl, kind, source) {
  const shader = gl.createShader(kind);
  gl.shaderSource(shader, source);
  gl.compileShader(shader);
  if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
    throw new Error(gl.getShaderInfoLog(shader));
  }
  return shader;
}

export function createSuperResolution() {
  const canvas = document.createElement("canvas");
  const gl = canvas.getContext("webgl2", { alpha: false, antialias: false, depth: false, failIfMajorPerformanceCaveat: true });
  if (!gl) return null;
  try {
    const program = gl.createProgram();
    const vertex = compile(gl, gl.VERTEX_SHADER, vertexShader);
    const fragment = compile(gl, gl.FRAGMENT_SHADER, fragmentShader);
    gl.attachShader(program, vertex);
    gl.attachShader(program, fragment);
    gl.linkProgram(program);
    gl.deleteShader(vertex);
    gl.deleteShader(fragment);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program));
    gl.useProgram(program);
    const input = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, input);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    let pending = null;
    let failed = false;
    return {
      get unavailable() { return failed || gl.isContextLost(); },
      close() {
        if (pending) gl.deleteSync(pending);
        gl.deleteTexture(input);
        gl.deleteProgram(program);
        canvas.width = 1;
        canvas.height = 1;
      },
      draw(frame, width, height) {
        if (this.unavailable) return null;
        if (pending) {
          const ready = gl.clientWaitSync(pending, 0, 0);
          if (ready === gl.TIMEOUT_EXPIRED) return null;
          gl.deleteSync(pending);
          pending = null;
          if (ready === gl.WAIT_FAILED) {
            failed = true;
            return null;
          }
        }
        if (canvas.width !== width || canvas.height !== height) {
          canvas.width = width;
          canvas.height = height;
          gl.viewport(0, 0, width, height);
        }
        try {
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, frame);
          gl.drawArrays(gl.TRIANGLES, 0, 3);
          if (gl.getError() !== gl.NO_ERROR) throw new Error("Super-resolution draw failed");
          pending = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
          if (!pending) throw new Error("Unable to track super-resolution work");
          gl.flush();
          return canvas;
        } catch {
          failed = true;
          return null;
        }
      },
    };
  } catch {
    gl.getExtension("WEBGL_lose_context")?.loseContext();
    return null;
  }
}
