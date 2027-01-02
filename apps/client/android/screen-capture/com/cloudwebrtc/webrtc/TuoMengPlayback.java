package com.cloudwebrtc.webrtc;

import android.annotation.TargetApi;
import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioPlaybackCaptureConfiguration;
import android.media.AudioRecord;
import android.media.projection.MediaProjection;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;

import org.webrtc.AudioSource;
import org.webrtc.AudioTrack;
import org.webrtc.MediaConstraints;
import org.webrtc.MediaStreamTrack;
import org.webrtc.PeerConnectionFactory;
import org.webrtc.audio.JavaAudioDeviceModule;

import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.locks.LockSupport;

/**
 * A WebRTC factory feeds one microphone into ALL of its senders. A separate
 * local track on the voice connection would therefore leak microphone audio.
 * This sender owns a separate factory, never opens an input device, and only
 * receives a single projection's MediaProjection playback samples.
 */
public final class TuoMengPlayback implements AutoCloseable {
    static final String KEY = "tuomengDisplayAudio";
    private static final String PREFIX = "tuomeng-playback-";
    private static final int RATE = 48000;
    private static final int FORMAT = AudioFormat.ENCODING_PCM_16BIT;
    private static final int CHANNEL = AudioFormat.CHANNEL_IN_MONO;
    private static final int FRAME = RATE / 100 * 2;
    private static final long PERIOD_NS = 10_000_000L;
    private static final Map<String, TuoMengPlayback> peers = new HashMap<>();
    private static TuoMengPlayback active;
    private static int ignoredAdapters;

    static void useVoiceNetworkPolicy(int networkIgnoreMask) {
        ignoredAdapters = networkIgnoreMask;
    }

    final String id = PREFIX + UUID.randomUUID();
    private final Handler main = new Handler(Looper.getMainLooper());
    private final TuoMengProjection.AudioStatus status;
    private final byte[] silence = new byte[FRAME];
    private final ExecutorService controls = Executors.newSingleThreadExecutor();
    private AudioRecord record;
    private JavaAudioDeviceModule module;
    private PeerConnectionFactory factory;
    private AudioSource source;
    AudioTrack track;
    private volatile boolean enabled;
    private boolean recording;
    private boolean closed;
    private boolean failed;
    private long lastSignal;
    private long nextFrame;
    private String lastStatus;

    private TuoMengPlayback(TuoMengProjection.AudioStatus status) {
        this.status = status;
    }

    @TargetApi(29)
    static TuoMengPlayback open(Context context, MediaProjection projection,
                                PeerConnectionFactory local, TuoMengProjection.AudioStatus status) {
        if (active != null || projection == null) throw new IllegalStateException("No playback grant");
        TuoMengPlayback owner = new TuoMengPlayback(status);
        try {
            // Positive usage allowlist excludes calls, notifications and alerts.
            // Exclude our UID too, including any media cues and the incoming call.
            AudioPlaybackCaptureConfiguration config = new AudioPlaybackCaptureConfiguration.Builder(projection)
                    .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                    .addMatchingUsage(AudioAttributes.USAGE_GAME)
                    .excludeUid(Process.myUid()).build();
            AudioFormat format = new AudioFormat.Builder().setSampleRate(RATE)
                    .setChannelMask(CHANNEL).setEncoding(FORMAT).build();
            int min = AudioRecord.getMinBufferSize(RATE, CHANNEL, FORMAT);
            if (min <= 0) throw new IllegalStateException("Playback format unavailable");
            owner.record = new AudioRecord.Builder().setAudioPlaybackCaptureConfig(config)
                    .setAudioFormat(format).setBufferSizeInBytes(Math.max(6 * FRAME, min * 2)).build();
            if (owner.record.getState() != AudioRecord.STATE_INITIALIZED) {
                throw new IllegalStateException("Playback recording unavailable");
            }
            owner.module = JavaAudioDeviceModule.builder(context)
                    .setInputSampleRate(RATE).setUseStereoInput(false).setAudioFormat(FORMAT)
                    .setEnableVolumeLogger(false)
                    .setUseHardwareAcousticEchoCanceler(false)
                    .setUseHardwareNoiseSuppressor(false)
                    .setAudioBufferCallback(owner::fill)
                    .createAudioDeviceModule();
            // Disable the ADM recorder BEFORE attaching to any factory. Without
            // a blocking mic read, WebRTC calls us in a tight loop (see fill).
            owner.module.setAudioRecordEnabled(false);
            PeerConnectionFactory.Options network = new PeerConnectionFactory.Options();
            network.networkIgnoreMask = ignoredAdapters;
            owner.factory = PeerConnectionFactory.builder().setOptions(network)
                    .setAudioDeviceModule(owner.module).createPeerConnectionFactory();
            MediaConstraints options = new MediaConstraints();
            for (String key : new String[]{"googEchoCancellation", "googAutoGainControl",
                                          "googNoiseSuppression", "googHighpassFilter"}) {
                options.mandatory.add(new MediaConstraints.KeyValuePair(key, "false"));
            }
            // Keep the stream and its track handles on the plugin's signalling
            // thread. This handle is never attachable to a microphone sender.
            owner.source = local.createAudioSource(options);
            owner.track = local.createAudioTrack(owner.id, owner.source);
            owner.track.setEnabled(false);
            active = owner;
            return owner;
        } catch (RuntimeException error) {
            owner.close();
            throw error;
        }
    }

    // Peer creation, attachment, disposal and projection lifecycle are serialized
    // on the Flutter platform thread. A previous grant cannot bind a new peer.
    static TuoMengPlayback resolve(String id) {
        return active != null && active.id.equals(id) ? active : null;
    }

    PeerConnectionFactory bind(String peer) {
        if (closed || active != this) throw new IllegalStateException("Expired playback grant");
        peers.put(peer, this);
        return factory;
    }

    static void detach(String peer) {
        TuoMengPlayback owner = peers.remove(peer);
        if (owner != null) owner.releaseIfIdle();
    }

    static boolean accepts(String peer, MediaStreamTrack track) {
        if (track == null) return true;
        TuoMengPlayback owner = peers.get(peer);
        return matches(owner == null ? null : owner.id, track.id(), owner != null && !owner.closed);
    }

    public static boolean matches(String owner, String track, boolean live) {
        if (owner == null) return !track.startsWith(PREFIX);
        return live && owner.equals(track) && track.startsWith(PREFIX);
    }

    static void setEnabled(String track, boolean value) {
        TuoMengPlayback owner = resolve(track);
        if (owner == null || owner.enabled == value) return;
        // Close the send gate immediately. Start/stop AudioRecord off the
        // Flutter thread so viewer joins and departures never block voice.
        owner.enabled = value;
        owner.controls.execute(owner::syncRecorder);
    }

    static void releaseTrack(String track) {
        TuoMengPlayback owner = resolve(track);
        if (owner != null) owner.close();
    }

    private synchronized void syncRecorder() {
        if (closed || failed || recording == enabled) return;
        try {
            if (enabled) {
                record.startRecording();
                if (record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                    throw new IllegalStateException("Could not start playback recording");
                }
                recording = true;
            } else {
                recording = false;
                record.stop();
                lastSignal = 0;
            }
        } catch (RuntimeException error) {
            failed = true;
            report("failed");
            main.post(this::close);
        }
    }

    private void report(String value) {
        if (value.equals(lastStatus)) return;
        lastStatus = value;
        main.post(() -> {
            if (!closed && active == this) status.onStatus(value);
        });
    }

    public static long nextDeadline(long scheduled, long now) {
        // Never catch up by publishing a backlog after a pause or a CPU stall.
        if (scheduled == 0 || now - scheduled >= PERIOD_NS) return now + PERIOD_NS;
        return scheduled + PERIOD_NS;
    }

    private long fill(ByteBuffer frame, int format, int channels, int rate,
                      int ignored, long timestamp) {
        // AudioDeviceModule requires exactly 10ms per callback, including
        // silence. Park only its dedicated thread and never hold a lock here:
        // the UI must still be able to revoke capture immediately.
        long now = System.nanoTime();
        while (nextFrame != 0 && nextFrame - now > 0 && !Thread.currentThread().isInterrupted()) {
            LockSupport.parkNanos(nextFrame - now);
            now = System.nanoTime();
        }
        nextFrame = nextDeadline(nextFrame, now);
        return fillSamples(frame, format, channels, rate);
    }

    private synchronized long fillSamples(ByteBuffer frame, int format, int channels, int rate) {
        frame.clear();
        if (frame.capacity() == FRAME) frame.put(silence);
        else while (frame.hasRemaining()) frame.put((byte) 0);
        frame.clear();
        if (closed || failed || !enabled || !recording || record == null) return 0;
        try {
            if (format != FORMAT || channels != 1 || rate != RATE || frame.capacity() != FRAME) {
                throw new IllegalStateException("Unexpected playback frame");
            }
            // Never block the capture callback or queue a recording for later.
            int size = record.read(frame, FRAME, AudioRecord.READ_NON_BLOCKING);
            if (size < 0 || record.getRecordingState() != AudioRecord.RECORDSTATE_RECORDING) {
                throw new IllegalStateException("Playback ended");
            }
            if (!enabled) {
                frame.clear();
                frame.put(silence);
                lastSignal = 0;
            } else {
                long now = SystemClock.elapsedRealtime();
                if (lastSignal == 0) lastSignal = now;
                for (int i = 1; i < size; i += 2) {
                    // Little-endian PCM16. Ignore low-level resampler noise.
                    int sample = (frame.get(i) << 8) | (frame.get(i - 1) & 255);
                    if (Math.abs(sample) > 12) {
                        lastSignal = now;
                        report("live");
                        break;
                    }
                }
                if (now - lastSignal >= 4500) report("silent");
            }
        } catch (RuntimeException error) {
            frame.clear();
            frame.put(silence);
            failed = true;
            report("failed");
            main.post(this::close);
        }
        frame.clear();
        return 0;
    }

    @Override public void close() {
        AudioRecord capture;
        synchronized (this) {
            if (closed) return;
            closed = true;
            enabled = false;
            capture = record;
            record = null;
        }
        controls.shutdown();
        if (active == this) active = null;
        if (capture != null) {
            try { capture.stop(); } catch (RuntimeException ignored) {}
            capture.release();
        }
        if (source != null) source.dispose();
        releaseIfIdle();
    }

    private void releaseIfIdle() {
        if (!closed || peers.containsValue(this)) return;
        if (factory != null) {
            factory.dispose();
            factory = null;
        }
        if (module != null) {
            module.release();
            module = null;
        }
    }
}
