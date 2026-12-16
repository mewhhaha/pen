import {suspend} from './device.js';
// WebGPU bindings for Goose. Descriptors are supplied field by field by
// Wasm. Resource names, pass order, pipelines and shaders all come from it.
export function webGPU(memory, canvas) {
  let device, encoder, pass, staging, context;
  const stack = [];
  let resources = new Map(), views = new Map(), live;
  const bytes = (p, n) => new Uint8Array(memory().buffer, Number(p), Number(n));
  const decoder = new TextDecoder();
  const text = (p, n) => decoder.decode(bytes(p, n).slice());
  function put(p, n, value) {
    if (n) stack.at(-1)[text(p, n)] = value;
    else stack.at(-1).push(value);
  }
  const create = method => id => resources.set(id, device[method](stack.pop()));
  // The slot belongs to a particular resource table and id. A drop,
  // reuse or rejected trial must never install an obsolete result.
  const compiling = new Set();
  async function pipeline(id, limit) {
    const table = resources, trial = live, descriptor = stack.pop();
    if (compiling.size >= limit) await Promise.race(compiling);
    await new Promise(resolve => requestAnimationFrame(resolve));
    if (!device.createRenderPipelineAsync) {
      table.set(id, device.createRenderPipeline(descriptor));
      return;
    }
    const job = device.createRenderPipelineAsync(descriptor).then(value => {
      if (table.get(id) === job) table.set(id, value);
      return value;
    }, error => {
      if (trial) trial.failed = true;
      console.warn(error.message);
      return null;
    }).finally(() => compiling.delete(job));
    compiling.add(job);
    trial?.jobs.push(job);
    table.set(id, job);
  }
  function bind(value) {
    if (!value) return 0;
    pass.setPipeline(value);
    return 1;
  }
  // gfx::frame normally resumes Wasm in a repaint. A shader, a
  // readback or a busy queue can move completion into a later task.
  let painting = false, picture;
  const submitted = new Set();
  function repaint() {
    if (!device) return;
    painting = true;
    setTimeout(() => { painting = false; }, 0);
  }
  function track() {
    const done = device.queue.onSubmittedWorkDone().then(
      () => submitted.delete(done), () => submitted.delete(done));
    submitted.add(done);
  }
  let timing = false, acquire = 0, repaintWait = 0;
  function surface() {
    if (!timing) return context.getCurrentTexture();
    const start = performance.now();
    const image = context.getCurrentTexture();
    acquire += performance.now() - start;
    return image;
  }
  async function nextPaint() {
    const start = timing ? performance.now() : 0;
    await new Promise(resolve => requestAnimationFrame(resolve));
    if (timing) repaintWait += performance.now() - start;
  }
  const imports = {
    wgpu_begin_timing() { timing = true; acquire = repaintWait = 0; },
    wgpu_end_timing(p) {
      timing = false;
      new Float64Array(memory().buffer, Number(p), 2).set([acquire, repaintWait]);
    },
    wgpu_open: suspend(async () => {
      const adapter = await navigator.gpu?.requestAdapter();
      if (!adapter) return 0;
      const requiredFeatures = stack.pop().filter(f => adapter.features.has(f));
      device = await adapter.requestDevice({requiredFeatures});
      context = canvas.getContext('webgpu');
      if (!context) throw Error('WebGPU canvas unavailable');
      context.configure({
        device, format: 'rgba8unorm', alphaMode: 'opaque',
        usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_DST,
      });
      device.addEventListener('uncapturederror', e => console.error(e.error.message));
      device.lost.then(info => {
        if (info.reason !== 'destroyed') console.error(info.message || 'WebGPU device lost');
      });
      return 1;
    }),
    wgpu_feature: (p, n) => device.features.has(text(p, n)),
    wgpu_dict: () => stack.push(Object.create(null)),
    wgpu_list: () => stack.push([]),
    wgpu_field: (p, n) => put(p, n, stack.pop()),
    wgpu_number: put,
    wgpu_bool: (p, n, v) => put(p, n, Boolean(v)),
    wgpu_text: (p, n, v, k) => put(p, n, text(v, k)),
    wgpu_ref: (p, n, id) => put(p, n, resources.get(id)),
    wgpu_view_ref: (p, n, id) => put(p, n, views.get(id)),
    wgpu_buffer: create('createBuffer'),
    wgpu_texture: create('createTexture'),
    wgpu_sampler: create('createSampler'),
    wgpu_module: create('createShaderModule'),
    wgpu_layout: create('createBindGroupLayout'),
    wgpu_group: create('createBindGroup'),
    wgpu_pipeline_layout: create('createPipelineLayout'),
    wgpu_preload_slot: () => compiling.size < 2,
    wgpu_pipeline: suspend(pipeline),
    wgpu_compute: create('createComputePipeline'),
    wgpu_view: (id, parent) => views.set(id, resources.get(parent).createView(stack.pop())),
    wgpu_drop: id => { resources.delete(id); views.delete(id); },
    // Validate a replacement in an independent resource table. The live
    // table stays usable even if a shader or bind group is rejected.
    wgpu_trial_begin: () => {
      live = { resources, views, jobs: [], failed: false };
      resources = new Map();
      views = new Map();
    },
    wgpu_trial_end: suspend(async () => {
      await Promise.all(live.jobs);
      const failed = live.failed;
      // Reading a preview already finished the encoder and checked its scope.
      const validating = Boolean(encoder);
      if (pass) pass.end();
      encoder?.finish();
      encoder = pass = null;
      stack.length = 0;
      for (const resource of resources.values()) resource.destroy?.();
      ({ resources, views } = live);
      live = undefined;
      const error = validating && await device.popErrorScope();
      if (error) console.warn(error.message);
      return error || failed ? 0 : 1;
    }),
    wgpu_encoder: () => {
      device.pushErrorScope('validation');
      encoder = device.createCommandEncoder();
    },
    wgpu_write: (id, offset, p, n) => device.queue.writeBuffer(resources.get(id), offset, bytes(p, n)),
    wgpu_texels: (id, mipLevel, x, y, z, w, h, stride, p, n) =>
      device.queue.writeTexture({texture: resources.get(id), mipLevel, origin: [x,y,z]},
        bytes(p, n), {bytesPerRow: stride}, [w,h]),
    wgpu_copy_buffer: (src, dst, size) => encoder.copyBufferToBuffer(
        resources.get(src), 0, resources.get(dst), 0, size),
    wgpu_copy: (src, dst, w, h, x, y) => encoder.copyTextureToTexture(
      {texture: resources.get(src)}, {texture: resources.get(dst), origin: [x,y]}, [w,h]),
    wgpu_render_pass: () => { pass = encoder.beginRenderPass(stack.pop()); },
    wgpu_compute_pass: () => { pass = encoder.beginComputePass(); },
    wgpu_end: () => { pass.end(); pass = null; },
    wgpu_set_pipeline: suspend(id => {
      const value = resources.get(id);
      return value instanceof Promise ? value.then(bind) : bind(value);
    }),
    wgpu_set_group: (i, id, p, n) => pass.setBindGroup(i, resources.get(id),
      new Uint32Array(memory().buffer, Number(p), Number(n))),
    wgpu_vertex: (i, id, offset, size) => pass.setVertexBuffer(i, resources.get(id), offset, size),
    wgpu_index: (id, fmt, n, offset, size) => pass.setIndexBuffer(resources.get(id), text(fmt, n), offset, size),
    wgpu_draw: (...args) => pass.draw(...args),
    wgpu_clear_buffer: (id, offset, size) => encoder.clearBuffer(resources.get(id), offset, size),
    wgpu_draw_indirect: (id, offset) => pass.drawIndexedIndirect(resources.get(id), offset),
    wgpu_draw_indexed: (...args) => pass.drawIndexed(...args),
    wgpu_viewport: (...args) => pass.setViewport(...args, 0, 1),
    wgpu_scissor: (...args) => pass.setScissorRect(...args),
    wgpu_blend: (...rgba) => pass.setBlendConstant(rgba),
    wgpu_stencil: ref => pass.setStencilReference(ref),
    wgpu_dispatch: (x, y, z) => pass.dispatchWorkgroups(x, y, z),
    wgpu_pace: suspend(limit => {
      if (submitted.size >= limit) return Promise.race(submitted);
    }),
    wgpu_present(id, w, h) {
      if (w !== canvas.width || h !== canvas.height || stack.length) throw Error('Invalid WebGPU picture');
      picture = {texture: resources.get(id), size: [w, h]};
    },
    wgpu_pixels: suspend(async (p, n) => {
      if (!painting) await nextPaint();
      const { width, height } = canvas;
      if (Number(n) !== width * height * 4) throw Error('Invalid filtered picture');
      device.queue.writeTexture({texture: surface()}, bytes(p, n),
        {bytesPerRow: width * 4}, [width, height]);
      track();
    }),
    wgpu_submit: suspend(async () => {
      // A worker round trip can span a repaint. Acquire the canvas
      // texture in the same task as submission or it may have expired.
      if (picture) {
        if (!painting) await nextPaint();
        encoder.copyTextureToTexture({texture: picture.texture}, {texture: surface()}, picture.size);
      }
      device.queue.submit([encoder.finish()]);
      if (picture) { track(); picture = undefined; }
      encoder = null;
      const error = await device.popErrorScope();
      if (error) throw Error(error.message);
    }),
    wgpu_read: suspend(async (id, w, h, p, n) => {
      const stride = Math.ceil(w / 64) * 256, size = h * stride;
      if (Number(n) !== w * h * 4 || stack.length) throw Error('Invalid WebGPU frame');
      if (!staging || staging.size < size) {
        staging?.destroy();
        staging = device.createBuffer({size, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST});
      }
      encoder.copyTextureToBuffer({texture: resources.get(id)}, {buffer: staging, bytesPerRow: stride}, [w,h]);
      device.queue.submit([encoder.finish()]);
      encoder = null;
      const error = await device.popErrorScope();
      if (error && live) {
        console.warn(error.message);
        return 0;
      }
      if (error) throw Error(error.message);
      await staging.mapAsync(GPUMapMode.READ);
      try {
        const data = new Uint8Array(staging.getMappedRange(0, size));
        const pixels = bytes(p, n);
        if (stride === w * 4) pixels.set(data);
        else for (let y = 0; y < h; y++) pixels.set(data.subarray(y*stride, y*stride+w*4), y*w*4);
      } finally { staging.unmap(); }
      return 1;
    }),
  };
  return { imports, repaint, pending: () => compiling.size, finished: () => Promise.all(submitted),
    dispose: () => { context?.unconfigure(); device?.destroy(); } };
}
