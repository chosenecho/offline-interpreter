package com.offline.interpreter

import org.junit.Assert.*
import org.junit.Test

class SessionTest {
    @Test fun undoKeepsNewCaptions() {
        val s = Session()
        s.start()
        s.clear()
        repeat(4) { s.tick() }
        assertTrue(s.visible.single().self)
        s.undo()
        assertEquals(sample.take(2), s.visible)
        s.clear()
        s.expire(s.undoToken)
        s.undo()
        assertTrue(s.visible.isEmpty())
    }

    @Test fun pauseFinishAndRestart() {
        val s = Session()
        s.start()
        s.toggle()
        s.tick()
        assertEquals(0, s.elapsed)
        s.toggle()
        repeat(40) { s.tick() }
        assertTrue(s.finished)
        assertEquals(sample, s.visible)
        s.toggle()
        assertEquals(sample.take(1), s.visible)
        s.end()
        assertFalse(s.active)
    }
}
