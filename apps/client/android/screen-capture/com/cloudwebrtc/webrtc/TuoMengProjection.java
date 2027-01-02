package com.cloudwebrtc.webrtc;

import android.content.Context;
import android.content.Intent;
import android.graphics.Point;
import android.media.projection.MediaProjection;
import android.os.Handler;
import android.os.Looper;
import android.view.WindowManager;

import com.cloudwebrtc.webrtc.utils.EglUtils;

import org.webrtc.PeerConnectionFactory;
import org.webrtc.SurfaceTextureHelper;
import org.webrtc.VideoSource;

/** One consent, one display. The foreground service owns it until released. */
public final class TuoMengProjection implements AutoCloseable {
    private static TuoMengProjection pending;
    private Intent consent;
    private final Runnable onStopped;
    private final boolean withAudio;
    private final AudioStatus status;
    TuoMengPlayback playback;
    private SurfaceTextureHelper helper;
    OrientationAwareScreenCapturer capturer;
    VideoSource source;
    int width, height;
    final int fps;

    public interface AudioStatus {
        void onStatus(String value);
    }

    public TuoMengProjection(Intent consent, int width, int height, int fps,
                             boolean withAudio, AudioStatus status, Runnable onStopped) {
        this.consent = consent;
        this.withAudio = withAudio;
        this.status = status;
        this.width = width;
        this.height = height;
        this.fps = fps;
        this.onStopped = onStopped;
    }

    public void allowCapture() {
        if (pending != null || consent == null) throw new IllegalStateException("Stale projection");
        pending = this;
    }

    static TuoMengProjection consume() {
        TuoMengProjection grant = pending;
        pending = null;
        return grant;
    }

    @SuppressWarnings("deprecation")
    void start(Context context, PeerConnectionFactory factory) {
        Point size = new Point();
        WindowManager wm = (WindowManager) context.getSystemService(Context.WINDOW_SERVICE);
        wm.getDefaultDisplay().getRealSize(size);
        int[] bounds = fit(size.x, size.y, width, height);
        width = bounds[0];
        height = bounds[1];
        source = factory.createVideoSource(true);
        source.adaptOutputFormat(width, height, fps);
        helper = SurfaceTextureHelper.create("TuoMengDisplay", EglUtils.getRootEglBaseContext());
        if (helper == null) throw new IllegalStateException("No display capture surface");
        capturer = new OrientationAwareScreenCapturer(consent, new MediaProjection.Callback() {
            @Override public void onStop() {
                // Do not stop the capturer on the texture thread: it waits for that thread.
                new Handler(Looper.getMainLooper()).post(onStopped);
            }
        });
        consent = null;
        capturer.initialize(helper, context, source.getCapturerObserver());
        // This capturer accepts portrait dimensions and swaps them on rotation.
        capturer.startCapture(Math.min(width, height), Math.max(width, height), fps);
        if (withAudio) {
            try {
                playback = TuoMengPlayback.open(context, capturer.playbackProjection(), factory, status);
            } catch (RuntimeException failure) {
                // The recorder has already been released. The display itself
                // is usable, so return video only and tell the publisher why.
                status.onStatus("failed");
            }
        }
    }

    /** Scale down only. Avoid stretching wide phones into a 16:9 frame. */
    public static int[] fit(int sw, int sh, int maxWidth, int maxHeight) {
        double scale = Math.min(1d, Math.min(
            (double) Math.max(maxWidth, maxHeight) / Math.max(sw, sh),
            (double) Math.min(maxWidth, maxHeight) / Math.min(sw, sh)));
        return new int[]{Math.max(2, (int)(sw * scale) & ~1), Math.max(2, (int)(sh * scale) & ~1)};
    }

    @Override public void close() {
        if (pending == this) pending = null;
        consent = null;
        if (playback != null) {
            // A failed audio teardown must never keep pixel capture running.
            try { playback.close(); } catch (RuntimeException ignored) {}
            playback = null;
        }
        // The SDK also stops its capturer when unpublishing. Its stop is idempotent.
        // Notification/system stop must cut off frames even if Dart is still busy.
        if (capturer != null) {
            capturer.stopCapture();
            capturer.dispose();
            capturer = null;
        }
        if (source != null) {
            source.dispose();
            source = null;
        }
        if (helper != null) {
            helper.dispose();
            helper = null;
        }
    }
}
