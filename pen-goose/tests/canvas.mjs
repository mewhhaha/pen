// Observe browser submissions without changing the shipped player.
// Headless Chromium needs a Vulkan compositor to share WebGPU textures.
export const browserArgs = ['--enable-unsafe-webgpu', '--enable-unsafe-swiftshader',
  '--use-angle=swiftshader', '--use-vulkan=swiftshader', '--enable-features=Vulkan'];

export function observeCanvas() {
  window.readbacks = 0;
  window.gpuPictures = 0;
  const draw = WebGL2RenderingContext.prototype.drawArrays;
  WebGL2RenderingContext.prototype.drawArrays = function (...args) {
    draw.apply(this, args);
    window.picture.call(this);
  };
  if (!window.GPUCanvasContext) return;

  const map = GPUBuffer.prototype.mapAsync;
  GPUBuffer.prototype.mapAsync = function (...args) {
    if (args[0] & GPUMapMode.READ) window.readbacks++;
    return map.apply(this, args);
  };
  let target, context;
  const texture = GPUCanvasContext.prototype.getCurrentTexture;
  GPUCanvasContext.prototype.getCurrentTexture = function () {
    context = this;
    target = texture.call(this);
    return target;
  };
  function presented() {
    target = null;
    window.gpuPictures++;
    window.picture.call(context);
  }
  const submit = GPUQueue.prototype.submit;
  GPUQueue.prototype.submit = function (...args) {
    submit.apply(this, args);
    if (target) presented();
  };
  const upload = GPUQueue.prototype.writeTexture;
  GPUQueue.prototype.writeTexture = function (...args) {
    upload.apply(this, args);
    if (args[0].texture === target) presented();
  };
}
