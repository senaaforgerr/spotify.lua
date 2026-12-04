//! Opens external links through an Android `ACTION_VIEW` intent.

use crate::jni::{checked, with_local_frame};
use ::jni::objects::{JObject, JValue};
use ::jni::{JNIEnv, JavaVM};

const ACTION_VIEW: &str = "android.intent.action.VIEW";
const FLAG_ACTIVITY_NEW_TASK: i32 = 0x1000_0000;

/// Starts an `ACTION_VIEW` activity for `url` from the application context.
pub fn open_url(vm: &JavaVM, url: &str) -> Result<(), String> {
    let mut env = vm
        .attach_current_thread()
        .map_err(|error| format!("attach java thread failed: {error}"))?;
    with_local_frame(&mut env, 16, |env| open_with_env(env, url))
}

fn open_with_env(env: &mut JNIEnv<'_>, url: &str) -> Result<(), String> {
    let application = application_context(env)?;

    let uri_text = env.new_string(url);
    let uri_text = checked(env, "url string", uri_text)?;
    let uri_class = env.find_class("android/net/Uri");
    let uri_class = checked(env, "FindClass Uri", uri_class)?;
    let uri = env.call_static_method(
        &uri_class,
        "parse",
        "(Ljava/lang/String;)Landroid/net/Uri;",
        &[JValue::Object(&uri_text)],
    );
    let uri = checked(env, "Uri.parse", uri)?;
    let uri = checked(env, "Uri.parse", uri.l())?;

    let action = env.new_string(ACTION_VIEW);
    let action = checked(env, "action string", action)?;
    let intent_class = env.find_class("android/content/Intent");
    let intent_class = checked(env, "FindClass Intent", intent_class)?;
    let intent = env.new_object(
        &intent_class,
        "(Ljava/lang/String;Landroid/net/Uri;)V",
        &[JValue::Object(&action), JValue::Object(&uri)],
    );
    let intent = checked(env, "new Intent", intent)?;

    let flagged = env.call_method(
        &intent,
        "addFlags",
        "(I)Landroid/content/Intent;",
        &[JValue::Int(FLAG_ACTIVITY_NEW_TASK)],
    );
    checked(env, "Intent.addFlags", flagged)?;

    let started = env.call_method(
        &application,
        "startActivity",
        "(Landroid/content/Intent;)V",
        &[JValue::Object(&intent)],
    );
    checked(env, "startActivity", started)?;
    Ok(())
}

/// Resolves the process `Application` without needing an `Activity`.
fn application_context<'local>(env: &mut JNIEnv<'local>) -> Result<JObject<'local>, String> {
    let class = env.find_class("android/app/ActivityThread");
    let class = checked(env, "FindClass ActivityThread", class)?;
    let value = env.call_static_method(
        &class,
        "currentApplication",
        "()Landroid/app/Application;",
        &[],
    );
    let value = checked(env, "currentApplication", value)?;
    let application = checked(env, "currentApplication", value.l())?;
    if application.is_null() {
        return Err("currentApplication: null application".to_owned());
    }
    Ok(application)
}
