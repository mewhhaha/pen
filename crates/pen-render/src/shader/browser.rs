//! Compile streamed pipelines outside the browser's GPU command stream.
//! wgpu 30 exposes the WebGPU device but only a synchronous pipeline builder.
//! Reuse its descriptor conversion and handle wrapping on either side of the
//! browser's async call. Only loader jobs creating one pipeline use this path.
use futures_util::{future::select_all, lock::Mutex};
use js_sys::{Function, Object, Promise, Reflect};
use wasm_bindgen::{JsCast, JsValue, closure::ScopedClosure};
use wasm_bindgen_futures::JsFuture;

/// Redirect one synchronous call on this device only. Never change a prototype
/// or hold the redirect across an await. A non-extensible device or an existing
/// instance override stays on wgpu's regular path.
fn redirect<T>(device: &Object, build: &impl Fn() -> T, mut create: impl FnMut(JsValue) -> JsValue) -> Option<T> {
    let key = JsValue::from_str("createRenderPipeline");
    if Object::has_own(device, &key) {
        return None;
    }
    let callback = ScopedClosure::<dyn FnMut(JsValue) -> JsValue>::borrow_mut_aborting(&mut create);
    if Reflect::set(device, &key, callback.as_js_value()) != Ok(true) {
        return None;
    }
    let value = build();
    assert_eq!(Reflect::delete_property(device, &key), Ok(true));
    Some(value)
}

pub(crate) async fn pipeline<T>(device: &wgpu::Device, build: impl Fn() -> T) -> Result<T, String> {
    // On backends that compile on the presentation queue, wait for a
    // repaint before starting more work. Other backends can keep a few
    // asynchronous compiles in flight without flooding the driver.
    static START: Mutex<()> = Mutex::new(());
    static SLOTS: [Mutex<()>; 3] = [const { Mutex::new(()) }; 3];
    let turn = START.lock().await;
    let (_slot, _, _) = select_all(SLOTS.iter().map(Mutex::lock)).await;
    if let Some(window) = web_sys::window() {
        let repaint = Promise::new(&mut |resolve, reject| {
            if let Err(error) = window.request_animation_frame(&resolve) {
                let _ = reject.call1(&JsValue::UNDEFINED, &error);
            }
        });
        let _ = JsFuture::from(repaint).await;
    } else {
        crate::platform::yield_now().await;
    }
    drop(turn);
    let Some(web) = device.as_webgpu() else {
        return super::checked(device, build).await;
    };
    let Ok(create) = Reflect::get(web, &"createRenderPipelineAsync".into()).and_then(JsCast::dyn_into::<Function>)
    else {
        return super::checked(device, build).await;
    };
    // This first wrapper is discarded immediately. No command ever sees it.
    let mut descriptor = None;
    if redirect(web, &build, |desc| {
        assert!(descriptor.replace(desc).is_none());
        JsValue::UNDEFINED
    })
    .is_none()
    {
        return super::checked(device, build).await;
    }
    let Some(descriptor) = descriptor else {
        return Err("expected one pipeline per loader job".into());
    };
    let error = |e: JsValue| format!("WebGPU pipeline compilation failed: {e:?}");
    let promise = create.call1(web, &descriptor).map_err(error)?;
    let handle = JsFuture::from(promise.unchecked_into::<js_sys::Promise>()).await.map_err(error)?;
    // The returned wgpu pipeline owns the actual GPU handle, so all render
    // passes and bundles can use it directly, with no lookup on draw.
    if let Some(result) = redirect(web, &build, |_| handle.clone()) {
        Ok(result)
    } else {
        super::checked(device, build).await
    }
}
