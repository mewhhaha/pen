// WebGPU bindings for Goose. Descriptors are supplied field by field by
// Wasm. Resource names, pass order, pipelines and shaders all come from it.
export function webGPU(memory, canvas) {
  let device, encoder, pass, staging, context;
  const stack = [];
  let resources = new Map(), views = new Map(), live;
  const bytes = (p, n) => new Uint8Array(memory().buffer, Number(p), Number(n));
  const decoder = new TextDecoder();
  const text = (p, n) => decoder.decode(bytes(p, n));
  function put(p, n, value) {
    if (n) stack.at(-1)[text(p, n)] = value;
    else stack.at(-1).push(value);
  }
  const create = method => id => resources.set(id, device[method](stack.pop()));
  const imports = {
    wgpu_open: new WebAssembly.Suspending(async () => {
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
    wgpu_pipeline: create('createRenderPipeline'),
    wgpu_compute: create('createComputePipeline'),
    wgpu_view: (id, parent) => views.set(id, resources.get(parent).createView(stack.pop())),
    wgpu_drop: id => { resources.delete(id); views.delete(id); },
    // Validate a replacement in an independent resource table. The live
    // table stays usable even if a shader or bind group is rejected.
    wgpu_trial_begin: () => {
      live = { resources, views };
      resources = new Map();
      views = new Map();
    },
    wgpu_trial_end: new WebAssembly.Suspending(async () => {
      if (pass) pass.end();
      encoder.finish();
      encoder = pass = null;
      stack.length = 0;
      for (const resource of resources.values()) resource.destroy?.();
      ({ resources, views } = live);
      live = undefined;
      const error = await device.popErrorScope();
      if (error) console.warn(error.message);
      return error ? 0 : 1;
    }),
    wgpu_encoder: () => {
      device.pushErrorScope('validation');
      encoder = device.createCommandEncoder();
    },
    wgpu_write: (id, offset, p, n) => device.queue.writeBuffer(resources.get(id), offset, bytes(p, n)),
    wgpu_texels: (id, mipLevel, x, y, z, w, h, stride, p, n) =>
      device.queue.writeTexture({texture: resources.get(id), mipLevel, origin: [x,y,z]},
        bytes(p, n), {bytesPerRow: stride}, [w,h]),
    wgpu_copy: (src, dst, w, h, x, y) => encoder.copyTextureToTexture(
      {texture: resources.get(src)}, {texture: resources.get(dst), origin: [x,y]}, [w,h]),
    wgpu_render_pass: () => { pass = encoder.beginRenderPass(stack.pop()); },
    wgpu_compute_pass: () => { pass = encoder.beginComputePass(); },
    wgpu_end: () => { pass.end(); pass = null; },
    wgpu_set_pipeline: id => pass.setPipeline(resources.get(id)),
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
    wgpu_present: (id, w, h) => {
      if (w !== canvas.width || h !== canvas.height || stack.length) throw Error('Invalid WebGPU picture');
      encoder.copyTextureToTexture({texture: resources.get(id)}, {texture: context.getCurrentTexture()}, [w, h]);
    },
    wgpu_pixels: (p, n) => {
      const { width, height } = canvas;
      if (Number(n) !== width * height * 4) throw Error('Invalid filtered picture');
      device.queue.writeTexture({texture: context.getCurrentTexture()}, bytes(p, n),
        {bytesPerRow: width * 4}, [width, height]);
    },
    wgpu_submit: new WebAssembly.Suspending(async () => {
      device.queue.submit([encoder.finish()]);
      encoder = null;
      const error = await device.popErrorScope();
      if (error) throw Error(error.message);
    }),
    wgpu_read: new WebAssembly.Suspending(async (id, w, h, p, n) => {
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
  return { imports, dispose: () => { context?.unconfigure(); device?.destroy(); } };
}
