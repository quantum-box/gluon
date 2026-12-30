//! `gl_call` for Kotlin: `com.quantumbox.gluon.dev.Rust.call`.

use crate::SERVICE;
use jni::JNIEnv;
use jni::objects::{JByteArray, JClass, JObject};
use jni::sys::{jint, jlong};
use vault_service::{Code, MESSAGE_MAX};
use zeroize::Zeroizing;

/// The number of the error in four bytes, 0 if there is none, and then the reply. Null only if Java has no memory left.
/// Java's own copies are wiped by the caller.
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_quantumbox_gluon_dev_Rust_call<'l>(env: JNIEnv<'l>, _: JClass<'l>, handle: jlong, op: jint, request: JByteArray<'l>) -> JByteArray<'l> {
    let result = read(&env, &request).and_then(|r| SERVICE.call(handle.cast_unsigned(), op.cast_unsigned(), &r));
    let answer = match &result {
        Ok(reply) => {
            let mut a = Zeroizing::new(Vec::with_capacity(4 + reply.len()));
            a.extend_from_slice(&[0; 4]);
            a.extend_from_slice(reply);
            a
        }
        Err(code) => Zeroizing::new((*code as i32).to_be_bytes().to_vec()),
    };
    env.byte_array_from_slice(&answer).unwrap_or_else(|_| JObject::null().into())
}

fn read(env: &JNIEnv<'_>, request: &JByteArray<'_>) -> Result<Zeroizing<Vec<u8>>, Code> {
    let len = env.get_array_length(request).ok().and_then(|n| usize::try_from(n).ok()).filter(|n| *n <= MESSAGE_MAX).ok_or(Code::BadRequest)?;
    let mut bytes = Zeroizing::new(vec![0i8; len]);
    env.get_byte_array_region(request, 0, &mut bytes).map_err(|_| Code::BadRequest)?;
    Ok(Zeroizing::new(bytes.iter().map(|b| b.cast_unsigned()).collect()))
}
