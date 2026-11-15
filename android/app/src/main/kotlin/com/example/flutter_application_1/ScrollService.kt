package com.example.flutter_application_1

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.view.accessibility.AccessibilityEvent

/** Performs swipe gestures on behalf of ring taps. Does not read screen content. */
class ScrollService : AccessibilityService() {
    companion object {
        var instance: ScrollService? = null
            private set
    }

    override fun onServiceConnected() {
        instance = this
    }

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}

    override fun onInterrupt() {}

    /** Swipe up (next) or down (previous) through the middle of the screen. */
    fun swipe(next: Boolean): Boolean {
        val m = resources.displayMetrics
        val x = m.widthPixels / 2f
        val low = m.heightPixels * 0.75f
        val high = m.heightPixels * 0.25f
        val path = Path().apply {
            moveTo(x, if (next) low else high)
            lineTo(x, if (next) high else low)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, 180)
        return dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, null)
    }
}
