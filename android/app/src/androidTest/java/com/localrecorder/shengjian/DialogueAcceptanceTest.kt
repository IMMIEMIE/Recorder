package com.localrecorder.shengjian

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.test.platform.app.InstrumentationRegistry
import com.localrecorder.live.*
import com.localrecorder.shengjian.ui.theme.ShengjianTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.PriorityQueue

class DialogueAcceptanceTest {
    @get:Rule val ui = createComposeRule()

    @Test fun waitingThenLateFinalAndScroll() {
        // Render the actual panels with a transport that never opens a socket or microphone.
        val rows = mutableStateOf<List<SubtitleRow>>(emptyList())
        val device = Fixture()
        val session = ConversationSession(device, { _, _, _, done -> done(emptyMap()) }, onChange = {
            rows.value = it.rows
        })
        val listA = LazyListState()
        val listB = LazyListState()
        val snack = SnackbarHostState()
        val waiting = InstrumentationRegistry.getInstrumentation().targetContext.getString(R.string.dialogue_translating_partner)
        ui.setContent {
            ShengjianTheme {
                DialogueScreen(rows.value, "zh", "en", SessionState.RECORDING, true, false, false,
                    "", snack, false, {}, { _, _ -> }, {}, {}, {}, {}, {}, listA = listA, listB = listB)
            }
        }
        ui.runOnIdle {
            session.configure(true, "zh", "en", "en")
            session.start(LiveTranslateConfig(language = "en"), "mock")
            device.lanes.forEach { it.onReady() }
            device.advance(0)
            device.send(1, final = false)
            device.send(2)
        }
        ui.onNodeWithText("Draft").assertIsDisplayed()
        ui.onNodeWithText(waiting).assertIsDisplayed()
        val first = rows.value.first()
        ui.runOnIdle { device.advance(3500) }
        // v0.9.5 lacks this presentation state. The offline gate separately pins that exact version.
        if (first.javaClass.methods.any { it.name == "getDialogueSettled" }) {
            ui.onNodeWithText(waiting).assertDoesNotExist()
            ui.onNodeWithText("Draft").assertIsDisplayed()
        }
        ui.runOnIdle { device.send(1, revision = true) }
        ui.onNodeWithText("Final 1").assertIsDisplayed()
        ui.onNodeWithText("Draft").assertDoesNotExist()
        ui.runOnIdle {
            assertEquals(first.key, rows.value.first().key)
            for (i in 3..32) device.send(i)
        }
        ui.onNodeWithText("Final 32").assertIsDisplayed()
        ui.onNodeWithText("车站见面32").assertIsDisplayed()
        ui.runOnIdle { listB.requestScrollToItem(12) }
        ui.runOnIdle {
            assertTrue(listB.firstVisibleItemIndex >= 10)
            device.send(33)
        }
        ui.onNodeWithText("车站见面33").assertIsDisplayed()
        ui.runOnIdle {
            assertTrue(listB.firstVisibleItemIndex >= 10)
            session.stop()
        }
    }

    private class Fixture : SessionPlatform {
        val lanes = mutableListOf<LiveTransport.Listener>()
        private var now = 0L
        private val tasks = PriorityQueue<Pair<Long, () -> Unit>>(compareBy { it.first })
        override fun elapsedMs() = now
        override fun post(block: () -> Unit) = block()
        override fun schedule(delayMs: Long, block: () -> Unit): Cancellable {
            val item = now + delayMs to block
            tasks.add(item)
            return Cancellable { tasks.remove(item) }
        }
        fun advance(ms: Long) {
            val end = now + ms
            while (tasks.isNotEmpty() && tasks.peek()!!.first <= end) {
                val (at, task) = tasks.remove()
                now = at
                task()
            }
            now = end
        }
        override fun transport(configuration: LiveTranslateConfig, listener: LiveTransport.Listener): LiveTransport {
            lanes.add(listener)
            return object : LiveTransport {
                override fun connect(configuration: LiveTranslateConfig, key: String) {}
                override fun append(pcm: ByteArray) = AppendResult.SENT
                override val queuedAudioBytes = 0
                override fun finish() = listener.onEnd(null, false)
                override fun cancel() {}
            }
        }
        fun send(i: Int, final: Boolean = true, revision: Boolean = false) {
            lanes.forEachIndexed { lane, out ->
                val id = "$lane-$i"
                if (!revision) {
                    out.onEvent(LiveSessionEvent.SpeechStart(id, i * 700, null))
                    out.onEvent(LiveSessionEvent.Link(id, "$id-out", null))
                }
                out.onEvent(LiveSessionEvent.Text(id, "车站见面$i", true, final, null))
                val text = when { lane == 0 -> "车站见面$i"; final -> "Final $i"; else -> "Draft" }
                out.onEvent(LiveSessionEvent.Text("$id-out", text, false, final, null))
            }
        }
        private var mic: ((ByteArray) -> Unit)? = null
        override fun startCapture(onChunk: (ByteArray) -> Unit, onError: (String) -> Unit) { mic = onChunk }
        override fun stopCapture() { mic = null }
        override fun sessionActive(active: Boolean) { if (active) schedule(0) { mic?.invoke(ByteArray(3200)) } }
        override fun speech(): SpeechOutput = error("captions only")
    }
}
