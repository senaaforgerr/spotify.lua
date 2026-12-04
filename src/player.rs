//! Audio playback through `android.media.MediaPlayer`.

use crate::ffi::{copy_text_slice, panic_message};
use crate::jni::{checked, get_vm};
use ::jni::objects::{GlobalRef, JValue};
use ::jni::JNIEnv;
use std::collections::VecDeque;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard};
use std::time::Duration;

pub const IDLE: i32 = 0;
pub const PREPARING: i32 = 1;
pub const PLAYING: i32 = 2;
pub const PAUSED: i32 = 3;
pub const BUFFERING: i32 = 4;
pub const ERROR: i32 = 5;

const COMMAND_CAPACITY: usize = 7;
const MAX_URL: usize = 8192;
const WAIT_SLICE: Duration = Duration::from_millis(250);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Command {
    Pause,
    Resume,
    Seek(i32),
    Volume(f32, f32),
}

#[derive(Default)]
struct CommandQueue {
    items: VecDeque<Command>,
}

impl CommandQueue {
    fn push(&mut self, command: Command) {
        if self.items.len() == COMMAND_CAPACITY {
            self.items.pop_front();
        }
        self.items.push_back(command);
    }

    fn drain(&mut self) -> Vec<Command> {
        self.items.drain(..).collect()
    }

    fn is_empty(&self) -> bool {
        self.items.is_empty()
    }
}

struct Playback {
    url: String,
    commands: Mutex<CommandQueue>,
    wake: Condvar,
}

impl Playback {
    fn new(url: &str) -> Self {
        Self {
            url: truncate(url, MAX_URL - 1),
            commands: Mutex::new(CommandQueue::default()),
            wake: Condvar::new(),
        }
    }
}

struct AudioState {
    current: Option<Arc<Playback>>,
    state: i32,
    position: i32,
    duration: i32,
    volume_left: f32,
    volume_right: f32,
    error: String,
}

impl AudioState {
    fn new() -> Self {
        Self {
            current: None,
            state: IDLE,
            position: 0,
            duration: 0,
            volume_left: 1.0,
            volume_right: 1.0,
            error: String::new(),
        }
    }
}

static AUDIO: LazyLock<Mutex<AudioState>> = LazyLock::new(|| Mutex::new(AudioState::new()));

fn lock_audio() -> MutexGuard<'static, AudioState> {
    AUDIO
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn lock_commands(playback: &Playback) -> MutexGuard<'_, CommandQueue> {
    playback
        .commands
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn truncate(text: &str, maximum: usize) -> String {
    if text.len() <= maximum {
        return text.to_owned();
    }
    let mut end = maximum;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

fn push_command(playback: &Playback, command: Command) {
    let mut queue = lock_commands(playback);
    queue.push(command);
    playback.wake.notify_one();
}

fn wait_and_drain(playback: &Playback) -> Vec<Command> {
    let mut queue = lock_commands(playback);
    if queue.is_empty() {
        let result = playback.wake.wait_timeout(queue, WAIT_SLICE);
        queue = match result {
            Ok((queue, _)) => queue,
            Err(poisoned) => poisoned.into_inner().0,
        };
    }
    queue.drain()
}

fn is_current(playback: &Arc<Playback>) -> bool {
    let audio = lock_audio();
    audio
        .current
        .as_ref()
        .is_some_and(|current| Arc::ptr_eq(current, playback))
}

fn set_telemetry(playback: &Arc<Playback>, state: i32, position: i32, duration: i32) {
    let mut audio = lock_audio();
    if audio
        .current
        .as_ref()
        .is_some_and(|current| Arc::ptr_eq(current, playback))
    {
        audio.state = state;
        audio.position = position;
        audio.duration = duration;
    }
}

fn set_audio_error(playback: &Arc<Playback>, message: &str) {
    {
        let mut audio = lock_audio();
        if audio
            .current
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, playback))
        {
            audio.state = ERROR;
            audio.error = message.to_owned();
        }
    }
    crate::log::error(message);
}

fn finish_current(playback: &Arc<Playback>, state: i32, position: i32) {
    let mut audio = lock_audio();
    if audio
        .current
        .as_ref()
        .is_some_and(|current| Arc::ptr_eq(current, playback))
    {
        audio.current = None;
        audio.state = state;
        audio.position = position;
    }
}

fn queue_current(command: Command) {
    let audio = lock_audio();
    if let Some(playback) = &audio.current {
        push_command(playback, command);
    }
}

fn clamp_volume(left: f32, right: f32) -> (f32, f32) {
    (left.clamp(0.0, 1.0), right.clamp(0.0, 1.0))
}

fn playback_state(paused: bool, playing: bool) -> i32 {
    if paused {
        PAUSED
    } else if playing {
        PLAYING
    } else {
        BUFFERING
    }
}

/// Starts a new track. Returns the same codes as the old native library.
pub fn audio_play(url: &str) -> i32 {
    if url.is_empty() {
        return -1;
    }
    if get_vm().is_none() {
        return -3;
    }

    let playback = Arc::new(Playback::new(url));
    {
        let mut audio = lock_audio();
        if let Some(previous) = audio.current.take() {
            previous.wake.notify_all();
        }
        audio.current = Some(Arc::clone(&playback));
        audio.state = PREPARING;
        audio.position = 0;
        audio.duration = 0;
        audio.error.clear();
    }

    let thread_playback = Arc::clone(&playback);
    let result = std::thread::Builder::new()
        .name("spaudio-audio".to_owned())
        .spawn(move || run_thread(thread_playback));

    if let Err(error) = result {
        let mut audio = lock_audio();
        if audio
            .current
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, &playback))
        {
            audio.current = None;
            audio.state = ERROR;
            audio.error = "thread create failed".to_owned();
        }
        drop(audio);
        crate::log::error(&format!("audio thread create failed: {error}"));
        return -5;
    }
    0
}

pub fn audio_pause() {
    queue_current(Command::Pause);
}

pub fn audio_resume() {
    queue_current(Command::Resume);
}

pub fn audio_stop() {
    let mut audio = lock_audio();
    if let Some(playback) = audio.current.take() {
        playback.wake.notify_all();
    }
    audio.state = IDLE;
    audio.position = 0;
    audio.duration = 0;
    audio.error.clear();
}

pub fn audio_seek(ms: i32) {
    queue_current(Command::Seek(ms.max(0)));
}

pub fn audio_set_volume(left: f32, right: f32) {
    let (left, right) = clamp_volume(left, right);
    let mut audio = lock_audio();
    audio.volume_left = left;
    audio.volume_right = right;
    if let Some(playback) = &audio.current {
        push_command(playback, Command::Volume(left, right));
    }
}

pub fn audio_state() -> i32 {
    lock_audio().state
}

pub fn audio_position_ms() -> i32 {
    lock_audio().position
}

pub fn audio_duration_ms() -> i32 {
    lock_audio().duration
}

pub fn audio_error(out: &mut [u8]) -> i32 {
    if out.is_empty() {
        return 0;
    }
    let audio = lock_audio();
    if audio.error.is_empty() {
        return 0;
    }
    copy_text_slice(out, &audio.error);
    1
}

enum TrackOutcome {
    Finished(i32),
    Error(String),
    Superseded,
}

fn run_thread(playback: Arc<Playback>) {
    let Some(vm) = get_vm() else {
        set_audio_error(&playback, "java vm unavailable");
        finish_current(&playback, ERROR, 0);
        return;
    };

    let mut env = match vm.attach_current_thread() {
        Ok(env) => env,
        Err(error) => {
            set_audio_error(&playback, &format!("attach java thread failed: {error}"));
            finish_current(&playback, ERROR, 0);
            return;
        }
    };

    let outcome = catch_unwind(AssertUnwindSafe(|| run_track(&mut env, &playback)));
    match outcome {
        Ok(outcome) => finish_outcome(&playback, outcome),
        Err(payload) => {
            let message = format!("panic in audio thread: {}", panic_message(payload.as_ref()));
            set_audio_error(&playback, &message);
            finish_current(&playback, ERROR, 0);
        }
    }
}

fn run_track(env: &mut JNIEnv<'_>, playback: &Arc<Playback>) -> TrackOutcome {
    let mut player = match MediaPlayer::new(env) {
        Ok(player) => player,
        Err(error) => return TrackOutcome::Error(error),
    };

    let result = catch_unwind(AssertUnwindSafe(|| play(env, &mut player, playback)));
    player.close(env);

    match result {
        Ok(Ok(outcome)) => outcome,
        Ok(Err(error)) => TrackOutcome::Error(error),
        Err(payload) => TrackOutcome::Error(format!(
            "panic in audio thread: {}",
            panic_message(payload.as_ref())
        )),
    }
}

fn play(
    env: &mut JNIEnv<'_>,
    player: &mut MediaPlayer,
    playback: &Arc<Playback>,
) -> Result<TrackOutcome, String> {
    player.open(env, &playback.url)?;
    if !is_current(playback) {
        return Ok(TrackOutcome::Superseded);
    }

    let duration = player.duration(env).unwrap_or(-1);
    let (left, right) = {
        let audio = lock_audio();
        (audio.volume_left, audio.volume_right)
    };
    if let Err(error) = player.set_volume(env, left, right) {
        crate::log::warn(&error);
    }

    player.start(env)?;
    set_telemetry(playback, PLAYING, 0, duration);

    let mut paused = false;
    loop {
        let commands = wait_and_drain(playback);
        if !is_current(playback) {
            return Ok(TrackOutcome::Superseded);
        }
        for command in commands {
            player.apply(env, command, &mut paused);
        }

        let position = player.position(env).unwrap_or(-1);
        let current_duration = player.duration(env).unwrap_or(-1);
        let active = player.playing(env).unwrap_or(false);

        if current_duration > 0 && position >= current_duration - 300 {
            return Ok(TrackOutcome::Finished(current_duration));
        }
        set_telemetry(
            playback,
            playback_state(paused, active),
            position,
            current_duration,
        );
    }
}

fn finish_outcome(playback: &Arc<Playback>, outcome: TrackOutcome) {
    match outcome {
        TrackOutcome::Finished(position) => finish_current(playback, IDLE, position),
        TrackOutcome::Error(message) => {
            set_audio_error(playback, &message);
            finish_current(playback, ERROR, 0);
        }
        TrackOutcome::Superseded => {}
    }
}

struct MediaPlayer {
    class: GlobalRef,
    player: Option<GlobalRef>,
}

impl MediaPlayer {
    fn new(env: &mut JNIEnv<'_>) -> Result<Self, String> {
        let class = env.find_class("android/media/MediaPlayer");
        let class = checked(env, "FindClass MediaPlayer", class)?;
        let class = env.new_global_ref(&class);
        let class = checked(env, "MediaPlayer global ref", class)?;
        Ok(Self {
            class,
            player: None,
        })
    }

    fn open(&mut self, env: &mut JNIEnv<'_>, url: &str) -> Result<(), String> {
        let object = env.new_object(&self.class, "()V", &[]);
        let object = checked(env, "new MediaPlayer", object)?;
        let player = env.new_global_ref(&object);
        self.player = Some(checked(env, "MediaPlayer global ref", player)?);

        let Some(player) = self.player.as_ref() else {
            return Err("MediaPlayer not open".to_owned());
        };
        let text = env.new_string(url);
        let text = checked(env, "url string", text)?;
        let result = env.call_method(
            player,
            "setDataSource",
            "(Ljava/lang/String;)V",
            &[JValue::Object(&text)],
        );
        checked(env, "setDataSource", result)?;
        let result = env.call_method(player, "prepare", "()V", &[]);
        checked(env, "prepare", result)?;
        Ok(())
    }

    fn start(&self, env: &mut JNIEnv<'_>) -> Result<(), String> {
        self.call_void(env, "start", "()V", &[])
    }

    fn pause(&self, env: &mut JNIEnv<'_>) -> Result<(), String> {
        self.call_void(env, "pause", "()V", &[])
    }

    fn seek(&self, env: &mut JNIEnv<'_>, ms: i32) -> Result<(), String> {
        self.call_void(env, "seekTo", "(I)V", &[JValue::Int(ms)])
    }

    fn set_volume(&self, env: &mut JNIEnv<'_>, left: f32, right: f32) -> Result<(), String> {
        self.call_void(
            env,
            "setVolume",
            "(FF)V",
            &[JValue::Float(left), JValue::Float(right)],
        )
    }

    fn position(&self, env: &mut JNIEnv<'_>) -> Result<i32, String> {
        let value = self.call_int(env, "getCurrentPosition", "()I")?;
        Ok(value.max(0))
    }

    fn duration(&self, env: &mut JNIEnv<'_>) -> Result<i32, String> {
        self.call_int(env, "getDuration", "()I")
    }

    fn playing(&self, env: &mut JNIEnv<'_>) -> Result<bool, String> {
        let Some(player) = self.player.as_ref() else {
            return Err("MediaPlayer not open".to_owned());
        };
        let value = env.call_method(player, "isPlaying", "()Z", &[]);
        let value = checked(env, "isPlaying", value)?;
        checked(env, "isPlaying", value.z())
    }

    fn apply(&self, env: &mut JNIEnv<'_>, command: Command, paused: &mut bool) {
        match command {
            Command::Pause => {
                if !*paused {
                    match self.pause(env) {
                        Ok(()) => *paused = true,
                        Err(error) => crate::log::warn(&error),
                    }
                }
            }
            Command::Resume => {
                if *paused {
                    match self.start(env) {
                        Ok(()) => *paused = false,
                        Err(error) => crate::log::warn(&error),
                    }
                }
            }
            Command::Seek(ms) => {
                if let Err(error) = self.seek(env, ms) {
                    crate::log::warn(&error);
                }
            }
            Command::Volume(left, right) => {
                if let Err(error) = self.set_volume(env, left, right) {
                    crate::log::warn(&error);
                }
            }
        }
    }

    fn call_void(
        &self,
        env: &mut JNIEnv<'_>,
        name: &str,
        signature: &str,
        args: &[JValue],
    ) -> Result<(), String> {
        let Some(player) = self.player.as_ref() else {
            return Err("MediaPlayer not open".to_owned());
        };
        let result = env.call_method(player, name, signature, args);
        checked(env, name, result)?;
        Ok(())
    }

    fn call_int(&self, env: &mut JNIEnv<'_>, name: &str, signature: &str) -> Result<i32, String> {
        let Some(player) = self.player.as_ref() else {
            return Err("MediaPlayer not open".to_owned());
        };
        let value = env.call_method(player, name, signature, &[]);
        let value = checked(env, name, value)?;
        checked(env, name, value.i())
    }

    fn close(&mut self, env: &mut JNIEnv<'_>) {
        if let Some(player) = self.player.take() {
            let result = env.call_method(&player, "release", "()V", &[]);
            if result.is_err() {
                let _ = env.exception_clear();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{clamp_volume, playback_state, Command, CommandQueue, BUFFERING, PAUSED, PLAYING};

    #[test]
    fn command_queue_drops_the_oldest_entry() {
        let mut queue = CommandQueue::default();
        for index in 0..8 {
            queue.push(Command::Seek(index));
        }
        let drained = queue.drain();
        assert_eq!(drained.len(), 7);
        assert_eq!(drained.first(), Some(&Command::Seek(1)));
        assert_eq!(drained.last(), Some(&Command::Seek(7)));
        assert!(queue.is_empty());
    }

    #[test]
    fn command_queue_preserves_order() {
        let mut queue = CommandQueue::default();
        queue.push(Command::Pause);
        queue.push(Command::Volume(0.5, 0.5));
        queue.push(Command::Resume);
        assert_eq!(
            queue.drain(),
            vec![Command::Pause, Command::Volume(0.5, 0.5), Command::Resume]
        );
    }

    #[test]
    fn volume_is_clamped() {
        assert_eq!(clamp_volume(-1.0, 2.0), (0.0, 1.0));
        assert_eq!(clamp_volume(0.25, 0.75), (0.25, 0.75));
    }

    #[test]
    fn playback_state_matches_media_player_flags() {
        assert_eq!(playback_state(false, true), PLAYING);
        assert_eq!(playback_state(true, true), PAUSED);
        assert_eq!(playback_state(false, false), BUFFERING);
        assert_eq!(playback_state(true, false), PAUSED);
    }
}
