package com.example.haemophilia_app

import android.content.Context
import android.graphics.*
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.google.mediapipe.framework.image.ByteBufferImageBuilder
import com.google.mediapipe.framework.image.MPImage
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.vision.core.ImageProcessingOptions
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.poselandmarker.PoseLandmarker
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.pose.PoseDetection
import com.google.mlkit.vision.pose.PoseDetector
import com.google.mlkit.vision.pose.Pose
import com.google.mlkit.vision.pose.defaults.PoseDetectorOptions
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/** One frame in flight. YUV packing and error-photo rendering never run on the UI thread. */
class LocalPoseBridge(
    messenger: BinaryMessenger,
    private val appContext: Context,
    setKeepScreenOn: (Boolean) -> Unit,
) {
    private val channel = MethodChannel(messenger, "hemo/local_pose")
    private val executor = Executors.newSingleThreadExecutor()
    /** JPEG encoding for review photos and snapshots, so it never delays pose detection. */
    private val encoder = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "hemo-photo-encoder").apply {
            priority = Thread.MIN_PRIORITY
            isDaemon = true
        }
    }
    private val main = Handler(Looper.getMainLooper())
    private val busy = AtomicBoolean(false)
    private var detector: PoseDetector? = null
    private val rotatedDetectors = mutableMapOf<Int, PoseDetector>()
    /** MediaPipe world-coordinate path, created only when an exercise needs it. */
    private var worldLandmarker: PoseLandmarker? = null
    private var temporalLandmarker: PoseLandmarker? = null
    private var videoTimestamp = 0L
    @Volatile private var useTemporalPose = false
    private val worldRotatedLandmarkers = mutableMapOf<Int, PoseLandmarker>()
    @Volatile private var useWorldPose = false
    @Volatile private var allowSideways = false
    private var preferredRotation = 0
    private var lastOrientationSearch = 0L
    private var previousCameraRotation = -1
    @Volatile private var closed = false
    private var released = false
    @Volatile private var generation = 0
    private var lastImage: ByteArray? = null
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastRotation = 0
    private var lastLandmarks: List<Map<String, Double>> = emptyList()

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "keepScreenOn" -> {
                    setKeepScreenOn(call.arguments == true)
                    result.success(null)
                }
                "initialize" -> {
                    val sideways = call.argument<Boolean>("sideways") == true
                    val world = call.argument<Boolean>("worldPose") == true
                    val temporal = world && call.argument<Boolean>("temporalPose") == true
                    executor.execute {
                        try {
                            if (world) {
                                if (temporal) temporalLandmarker() else worldLandmarker()
                            } else if (detector == null) {
                                detector = PoseDetection.getClient(
                                    PoseDetectorOptions.Builder().setDetectorMode(PoseDetectorOptions.STREAM_MODE).build())
                            }
                            allowSideways = sideways
                            useTemporalPose = temporal
                            useWorldPose = world
                            main.post { result.success(null) }
                        } catch (failure: Throwable) {
                            if (failure !is Exception && failure !is LinkageError) throw failure
                            val code = if (world) "WORLD_POSE_UNAVAILABLE" else "POSE_UNAVAILABLE"
                            main.post { result.error(code, failure.message ?: failure.javaClass.simpleName, null) }
                        }
                    }
                }
                "reset" -> {
                    generation++
                    executor.execute {
                        lastImage = null
                        lastLandmarks = emptyList()
                        preferredRotation = 0
                        lastOrientationSearch = 0
                        previousCameraRotation = -1
                        temporalLandmarker?.close(); temporalLandmarker = null
                        videoTimestamp = 0L
                        main.post { result.success(null) }
                    }
                }
                "detect" -> {
                    val arguments = call.arguments as? Map<*, *>
                    if (arguments == null || (!useWorldPose && detector == null)) {
                        result.error("NOT_READY", "Initialize joint tracking first.", null)
                    } else if (!busy.compareAndSet(false, true)) {
                        result.success(null) // Drop, never queue a stale image.
                    } else {
                        val frameGeneration = generation
                        executor.execute {
                            try {
                                val w = (arguments["width"] as Number).toInt()
                                val h = (arguments["height"] as Number).toInt()
                                val rotation = (arguments["rotation"] as Number).toInt()
                                require(w > 0 && h > 0 && w % 2 == 0 && h % 2 == 0)
                                val planes = arguments["planes"] as List<*>
                                val nv21 = packNv21(planes, w, h)
                                processFrame(nv21, w, h, rotation, frameGeneration, result)
                            } catch (e: Throwable) {
                                if (e !is Exception && e !is LinkageError) throw e
                                busy.set(false)
                                if (closed) releaseResources()
                                main.post { if (!closed) result.error("FRAME_FORMAT", e.message ?: e.javaClass.simpleName, null) }
                            }
                        }
                    }
                }
                // Both photo requests copy the latest frame reference on the
                // detection thread (cheap) and encode on the low-priority encoder.
                "reviewImage" -> executor.execute {
                    val frame = latestFrame()
                    encodeLater(result) { frame?.let { reviewImage(it) } }
                }
                "snapshot" -> executor.execute {
                    val frame = latestFrame()
                    val maxSide = (call.argument<Number>("maxSide") ?: 640).toInt().coerceIn(160, 1280)
                    encodeLater(result) { frame?.let { snapshotImage(it, maxSide) } }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun detectorFor(extraRotation: Int): PoseDetector = if (extraRotation == 0) detector!!
        else rotatedDetectors.getOrPut(extraRotation) {
            PoseDetection.getClient(PoseDetectorOptions.Builder()
                .setDetectorMode(PoseDetectorOptions.STREAM_MODE).build())
        }

    /**
     * MediaPipe PoseLandmarker for the world-coordinate exercises. The model is
     * the bundled `pose_landmarker_lite.task`; one instance per extra rotation
     * mirrors the ML Kit path. Created on first use so exercises that stay on
     * ML Kit never pay for the second model.
     */
    private fun worldLandmarkerFor(extraRotation: Int): PoseLandmarker {
        if (extraRotation == 0) return worldLandmarker()
        return worldRotatedLandmarkers.getOrPut(extraRotation) { createWorldLandmarker() }
    }

    private fun worldLandmarker(): PoseLandmarker {
        worldLandmarker?.let { return it }
        val created = createWorldLandmarker()
        worldLandmarker = created
        return created
    }

    /** Dedicated full VIDEO model. The independent elbow retains its IMAGE task. */
    private fun temporalLandmarker(): PoseLandmarker {
        temporalLandmarker?.let { return it }
        val created = PoseLandmarker.createFromOptions(appContext,
            PoseLandmarker.PoseLandmarkerOptions.builder()
                .setBaseOptions(BaseOptions.builder()
                    .setModelAssetPath("pose_landmarker_full.task").build())
                .setRunningMode(RunningMode.VIDEO)
                .setNumPoses(1)
                .build())
        temporalLandmarker = created
        videoTimestamp = 0L
        return created
    }

    private fun createWorldLandmarker(): PoseLandmarker = PoseLandmarker.createFromOptions(
        appContext,
        PoseLandmarker.PoseLandmarkerOptions.builder()
            .setBaseOptions(
                BaseOptions.builder().setModelAssetPath("pose_landmarker_lite.task").build())
            .setRunningMode(RunningMode.IMAGE)
            .setNumPoses(1)
            .build())

    private fun processFrame(bytes: ByteArray, w: Int, h: Int, cameraRotation: Int,
                             frameGeneration: Int, result: MethodChannel.Result) {
        val outW = if (cameraRotation % 180 == 0) w else h
        val outH = if (cameraRotation % 180 == 0) h else w
        if (previousCameraRotation != cameraRotation) {
            preferredRotation = 0; lastOrientationSearch = 0
            if (useTemporalPose) {
                temporalLandmarker?.close(); temporalLandmarker = null
                videoTimestamp = 0L
            }
            previousCameraRotation = cameraRotation
        }
        fun input(extra: Int) = InputImage.fromByteArray(bytes, w, h,
            (cameraRotation + extra) % 360, InputImage.IMAGE_FORMAT_NV21)
        fun points(pose: Pose, extra: Int): List<Map<String, Double>> {
            val rotatedW = if (extra % 180 == 0) outW else outH
            val rotatedH = if (extra % 180 == 0) outH else outW
            return (0..32).map { id ->
                val p = pose.getPoseLandmark(id)
                val x = (p?.position3D?.x ?: 0f).toDouble() / rotatedW
                val y = (p?.position3D?.y ?: 0f).toDouble() / rotatedH
                // Undo the optional body-orientation rotation. Preview and review
                // photos always use the original upright camera coordinates.
                val xy = cameraCoordinates(x,y,extra)
                mapOf("x" to xy.first, "y" to xy.second,
                    "z" to (p?.position3D?.z ?: 0f).toDouble() / outW,
                    "visibility" to (p?.inFrameLikelihood ?: 0f).toDouble())
            }
        }
        fun quality(p: List<Map<String, Double>>): Double {
            fun side(ids: List<Int>): Double {
                if (ids.any { p[it].getValue("x") !in 0.0..1.0 || p[it].getValue("y") !in 0.0..1.0 }) return 0.0
                for ((a,b) in ids.zipWithNext()) {
                    val dx=(p[a].getValue("x")-p[b].getValue("x"))*outW
                    val dy=(p[a].getValue("y")-p[b].getValue("y"))*outH
                    if (Math.hypot(dx,dy) < 12) return 0.0
                }
                return ids.minOf { p[it].getValue("visibility") }
            }
            return maxOf(side(listOf(11,23,25,27)), side(listOf(12,24,26,28)))
        }
        fun finish(p: List<Map<String, Double>>, extra: Int, score: Double,
                   world: List<Map<String, Double>>? = null) {
            if (generation == frameGeneration) {
                preferredRotation = extra
                lastImage = bytes; lastWidth=w; lastHeight=h; lastRotation=cameraRotation
                lastLandmarks=p
            }
            busy.set(false)
            if (closed) releaseResources()
            val payload = mutableMapOf<String, Any?>("landmarks" to p,
                "width" to outW, "height" to outH, "poseRotation" to extra,
                "trackingQuality" to score)
            if (world != null) {
                payload["world_landmarks"] = world
                payload["angle_source"] = "pose_world_landmarks"
                payload["pose_model"] = if (useTemporalPose) "pose_landmarker_full_v1" else "pose_landmarker_lite_v1"
                payload["pose_mode"] = if (useTemporalPose) "VIDEO" else "IMAGE"
            }
            main.post { if (!closed) result.success(payload) }
        }
        fun fail(e: Exception) {
            busy.set(false)
            if (closed) releaseResources()
            main.post { if (!closed) result.error("POSE_FAILED", e.message, null) }
        }
        if (useWorldPose) {
            // The world-coordinate exercises use MediaPipe Pose and never the
            // ML Kit path. Failures are surfaced rather than silently falling
            // back to image-plane angles, which the rule engine must not mix.
            try {
                val extra = 0
                val mpImage = nv21Image(bytes, w, h, cameraRotation)
                val options = ImageProcessingOptions.builder()
                    .setRotationDegrees(0).build()
                val detected = try {
                    if (useTemporalPose) {
                        val task = temporalLandmarker()
                        videoTimestamp = maxOf(SystemClock.uptimeMillis(), videoTimestamp + 1)
                        task.detectForVideo(mpImage, options, videoTimestamp)
                    } else worldLandmarkerFor(extra).detect(mpImage, options)
                } finally {
                    mpImage.close()
                }
                val imagePoints = worldImagePoints(detected, extra)
                if (imagePoints == null) {
                    finish(emptyList(), extra, 0.0, emptyList())
                } else {
                    finish(imagePoints, extra, quality(imagePoints), worldPoints(detected))
                }
            } catch (e: Exception) {
                fail(e)
            }
            return
        }
        val primary = if (allowSideways) preferredRotation else 0
        detectorFor(primary).process(input(primary)).addOnSuccessListener(executor) { pose ->
            val first=points(pose,primary); val firstQuality=quality(first)
            val now=SystemClock.elapsedRealtime()
            val search=allowSideways && generation==frameGeneration &&
                (lastOrientationSearch==0L || (firstQuality<.45 && now-lastOrientationSearch>2000))
            if (!search) {
                finish(first,primary,firstQuality)
            } else {
                lastOrientationSearch=now
                val candidates=listOf(0,90,270).filter { it!=primary }
                fun next(index: Int, best: List<Map<String, Double>>, bestRotation: Int, bestQuality: Double) {
                    if (index>=candidates.size || generation!=frameGeneration || closed) {
                        finish(best,bestRotation,bestQuality); return
                    }
                    val extra=candidates[index]
                    try {
                        detectorFor(extra).process(input(extra)).addOnSuccessListener(executor) { alternative ->
                            val p=points(alternative,extra); val score=quality(p)
                            if (score>bestQuality+.05) next(index+1,p,extra,score)
                            else next(index+1,best,bestRotation,bestQuality)
                        }.addOnFailureListener(executor) { next(index+1,best,bestRotation,bestQuality) }
                    } catch (_: Exception) { next(index+1,best,bestRotation,bestQuality) }
                }
                next(0,first,primary,firstQuality)
            }
        }.addOnFailureListener(executor) { fail(it) }
    }

    /**
     * PoseLandmarker does not accept MPImage NV21 (format 4). Convert the packed
     * camera frame to supported RGB on the detection worker, without a lossy
     * JPEG round trip. Rotate pixels upright before inference so normalized
     * landmarks and the preview are in the same frame. Do not mirror pixels;
     * the Flutter overlay mirrors exactly once for a front camera.
     */
    private fun nv21Image(bytes: ByteArray, w: Int, h: Int, rotation: Int): MPImage {
        require(bytes.size >= w * h * 3 / 2)
        val direct = ByteBuffer.allocateDirect(w * h * 3)
        val turn = ((rotation % 360) + 360) % 360
        require(turn % 90 == 0)
        val outW = if (turn % 180 == 0) w else h
        val outH = if (turn % 180 == 0) h else w
        val chromaStart = w * h
        for (y in 0 until h) {
            for (x in 0 until w) {
                val luminance = ((bytes[y * w + x].toInt() and 255) - 16).coerceAtLeast(0)
                val chroma = chromaStart + (y / 2) * w + (x and -2)
                val v = (bytes[chroma].toInt() and 255) - 128
                val u = (bytes[chroma + 1].toInt() and 255) - 128
                val scaledY = 1192 * luminance
                val dx = when (turn) { 90 -> h - 1 - y; 180 -> w - 1 - x; 270 -> y; else -> x }
                val dy = when (turn) { 90 -> x; 180 -> h - 1 - y; 270 -> w - 1 - x; else -> y }
                val offset = (dy * outW + dx) * 3
                direct.put(offset, ((scaledY + 1634 * v) shr 10).coerceIn(0, 255).toByte())
                direct.put(offset + 1, ((scaledY - 833 * v - 400 * u) shr 10).coerceIn(0, 255).toByte())
                direct.put(offset + 2, ((scaledY + 2066 * u) shr 10).coerceIn(0, 255).toByte())
            }
        }
        direct.rewind()
        return ByteBufferImageBuilder(direct, outW, outH, MPImage.IMAGE_FORMAT_RGB).build()
    }

    /**
     * Normalized image-space landmarks for the wireframe. MediaPipe returns
     * them in the rotated (upright) frame, matching the ML Kit path, so the
     * body-orientation undo only applies when a non-zero extra rotation was
     * requested.
     */
    private fun worldImagePoints(
        detected: com.google.mediapipe.tasks.vision.poselandmarker.PoseLandmarkerResult,
        extra: Int,
    ): List<Map<String, Double>>? {
        val pose = detected.landmarks().firstOrNull() ?: return null
        if (pose.size < 33) return null
        return (0..32).map { id ->
            val p = pose[id]
            val xy = cameraCoordinates(p.x().toDouble(), p.y().toDouble(), extra)
            buildMap {
                put("x", xy.first)
                put("y", xy.second)
                put("z", p.z().toDouble())
                put("visibility", p.visibility().orElse(0f).toDouble())
                if (p.presence().isPresent) put("presence", p.presence().get().toDouble())
            }
        }
    }

    /**
     * World landmarks in MediaPipe's estimated metres, relative to the hip
     * midpoint. These feed the elbow angle rule engine directly; no pixel scale
     * is involved. Deliberately NOT passed through `cameraCoordinates`: that
     * helper undoes a rotation about the normalized image centre, which is
     * meaningless in metres. The elbow angle is measured between three
     * landmarks, so it is invariant under any rigid rotation of them; left and
     * right come from the landmark indices, not from their positions.
     * Confidence is carried through so the engine can reject unreliable frames.
     */
    private fun worldPoints(
        detected: com.google.mediapipe.tasks.vision.poselandmarker.PoseLandmarkerResult,
    ): List<Map<String, Double>> {
        val pose = detected.worldLandmarks().firstOrNull() ?: return emptyList()
        val image = detected.landmarks().firstOrNull()
        if (pose.size < 33) return emptyList()
        return (0..32).map { id ->
            val p = pose[id]
            val point = mutableMapOf(
                "x" to p.x().toDouble(),
                "y" to p.y().toDouble(),
                "z" to p.z().toDouble(),
                "visibility" to p.visibility().orElse(
                    image?.getOrNull(id)?.visibility()?.orElse(0f) ?: 0f).toDouble(),
            )
            // Presence is optional in the Tasks API. Missing is not a measured
            // zero: fabricating 0 makes the elbow engine reject every joint.
            val presence = if (p.presence().isPresent) p.presence()
                else image?.getOrNull(id)?.presence()
            if (presence != null && presence.isPresent) {
                point["presence"] = presence.get().toDouble()
            }
            point
        }
    }

    private fun packNv21(planes: List<*>, w: Int, h: Int): ByteArray {
        require(planes.size == 3) { "Expected three YUV420 camera planes." }
        val data = planes.map { (it as Map<*, *>)["bytes"] as ByteArray }
        val row = planes.map { ((it as Map<*, *>)["rowStride"] as Number).toInt() }
        val pixel = planes.map { ((it as Map<*, *>)["pixelStride"] as Number).toInt() }
        val out = ByteArray(w * h * 3 / 2)
        for (y in 0 until h) for (x in 0 until w) out[y*w+x] = data[0][y*row[0]+x*pixel[0]]
        var offset = w*h
        for (y in 0 until h/2) for (x in 0 until w/2) {
            out[offset++] = data[2][y*row[2]+x*pixel[2]]
            out[offset++] = data[1][y*row[1]+x*pixel[1]]
        }
        return out
    }

    /** Immutable view of the latest analysed frame. lastImage is replaced, never mutated. */
    private class FrameCopy(
        val nv21: ByteArray, val width: Int, val height: Int, val rotation: Int,
        val landmarks: List<Map<String, Double>>,
    )

    private fun latestFrame(): FrameCopy? {
        val nv21 = lastImage ?: return null
        return FrameCopy(nv21, lastWidth, lastHeight, lastRotation, lastLandmarks)
    }

    private fun encodeLater(result: MethodChannel.Result, work: () -> ByteArray?) {
        if (closed || encoder.isShutdown) {
            main.post { if (!closed) result.success(null) }
            return
        }
        try {
            encoder.execute {
                try {
                    val bytes = work()
                    main.post { if (!closed) result.success(bytes) }
                } catch (e: Exception) {
                    main.post { if (!closed) result.error("PHOTO_FAILED", e.message, null) }
                }
            }
        } catch (e: RejectedExecutionException) {
            main.post { if (!closed) result.success(null) }
        }
    }

    private fun uprightBitmap(frame: FrameCopy): Bitmap {
        val jpeg = ByteArrayOutputStream()
        YuvImage(frame.nv21, ImageFormat.NV21, frame.width, frame.height, null)
            .compressToJpeg(Rect(0, 0, frame.width, frame.height), 85, jpeg)
        val source = BitmapFactory.decodeByteArray(jpeg.toByteArray(), 0, jpeg.size())
        if (frame.rotation % 360 == 0) return source
        val matrix = Matrix().apply { postRotate(frame.rotation.toFloat()) }
        val rotated = Bitmap.createBitmap(source, 0, 0, source.width, source.height, matrix, true)
        if (rotated != source) source.recycle()
        return rotated
    }

    /** Clean (unannotated), downscaled JPEG for clinician review and research. */
    private fun snapshotImage(frame: FrameCopy, maxSide: Int): ByteArray {
        val upright = uprightBitmap(frame)
        val scale = minOf(1f, maxSide.toFloat() / maxOf(upright.width, upright.height))
        val output = if (scale < 1f) Bitmap.createScaledBitmap(
            upright, (upright.width * scale).toInt().coerceAtLeast(1),
            (upright.height * scale).toInt().coerceAtLeast(1), true) else upright
        val jpeg = ByteArrayOutputStream()
        output.compress(Bitmap.CompressFormat.JPEG, 80, jpeg)
        if (output != upright) output.recycle()
        upright.recycle()
        return jpeg.toByteArray()
    }

    private fun reviewImage(frame: FrameCopy): ByteArray? {
        val marks = frame.landmarks
        if (marks.size < 33) return null
        val rotated = uprightBitmap(frame)
        val annotated = rotated.copy(Bitmap.Config.ARGB_8888, true)
        val canvas = Canvas(annotated)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(230, 65, 70); strokeWidth = 3f }
        val edges = arrayOf(11 to 12,11 to 13,13 to 15,12 to 14,14 to 16,
            11 to 23,12 to 24,23 to 24,23 to 25,25 to 27,24 to 26,26 to 28,27 to 29,28 to 30)
        for ((a,b) in edges) {
            val p = marks[a]; val q = marks[b]
            if (p.getValue("visibility") >= .5 && q.getValue("visibility") >= .5)
                canvas.drawLine((p.getValue("x")*annotated.width).toFloat(), (p.getValue("y")*annotated.height).toFloat(),
                    (q.getValue("x")*annotated.width).toFloat(), (q.getValue("y")*annotated.height).toFloat(), paint)
        }
        for (p in marks) if (p.getValue("visibility") >= .5)
            canvas.drawCircle((p.getValue("x")*annotated.width).toFloat(), (p.getValue("y")*annotated.height).toFloat(), 4f, paint)
        val output = ByteArrayOutputStream()
        annotated.compress(Bitmap.CompressFormat.JPEG, 75, output)
        rotated.recycle(); annotated.recycle()
        return output.toByteArray()
    }

    fun close() {
        closed = true
        channel.setMethodCallHandler(null)
        if (!busy.get()) executor.execute { releaseResources() }
    }

    private fun releaseResources() {
        if (released) return
        released = true
        detector?.close(); detector = null
        rotatedDetectors.values.forEach { it.close() }
        rotatedDetectors.clear()
        temporalLandmarker?.close(); temporalLandmarker = null
        worldLandmarker?.close(); worldLandmarker = null
        worldRotatedLandmarkers.values.forEach { it.close() }
        worldRotatedLandmarkers.clear()
        executor.shutdown()
        encoder.shutdown()
    }
}
