package io.flyxmesh.android

import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path

@Composable
internal fun FlyxBrandMark(color: Color, modifier: Modifier) {
    Canvas(modifier) {
        val scale = minOf(size.width, size.height) / 224
        val left = (size.width - 256 * scale) / 2
        val top = (size.height - 256 * scale) / 2
        for ((alpha, coordinates) in waves) {
            fun x(index: Int) = left + coordinates[index] * scale
            fun y(index: Int) = top + coordinates[index] * scale
            val path = Path().apply {
                moveTo(x(0), y(1))
                for (i in 2 until coordinates.size step 6) {
                    cubicTo(x(i), y(i + 1), x(i + 2), y(i + 3), x(i + 4), y(i + 5))
                }
                close()
            }
            drawPath(path, color.copy(alpha = alpha))
        }
    }
}

private val waves = listOf(
    0.3f to floatArrayOf(
        46f, 160f, 47.7f, 159.2f, 51.7f, 156.3f, 56f, 155f, 60.3f, 153.7f,
        66.7f, 152f, 72f, 152f, 77.3f, 152f, 82.7f, 153.2f, 88f, 155f,
        93.3f, 156.8f, 98.7f, 160.2f, 104f, 163f, 109.3f, 165.8f, 114.7f, 169.3f,
        120f, 172f, 125.3f, 174.7f, 130.7f, 177.5f, 136f, 179f, 141.3f, 180.5f,
        147.3f, 180.3f, 152f, 181f, 156.7f, 181.7f, 162f, 182.7f, 164f, 183f,
        162f, 183.5f, 156.7f, 184.8f, 152f, 186f, 147.3f, 187.2f, 141.3f, 189.2f,
        136f, 190f, 130.7f, 190.8f, 125.3f, 191.3f, 120f, 191f, 114.7f, 190.7f,
        109.3f, 189.8f, 104f, 188f, 98.7f, 186.2f, 93.3f, 182.7f, 88f, 180f,
        82.7f, 177.3f, 77.3f, 174.5f, 72f, 172f, 66.7f, 169.5f, 60.3f, 167f,
        56f, 165f, 51.7f, 163f, 47.7f, 160.8f, 46f, 160f,
    ),
    0.6f to floatArrayOf(
        46f, 124f, 47.7f, 123.3f, 51.7f, 121.7f, 56f, 120f, 60.3f, 118.3f,
        66.7f, 115.3f, 72f, 114f, 77.3f, 112.7f, 82.7f, 111.8f, 88f, 112f,
        93.3f, 112.2f, 98.7f, 113.5f, 104f, 115f, 109.3f, 116.5f, 114.7f, 118.2f,
        120f, 121f, 125.3f, 123.8f, 130.7f, 128.8f, 136f, 132f, 141.3f, 135.2f,
        146.7f, 137.7f, 152f, 140f, 157.3f, 142.3f, 162.7f, 144.8f, 168f, 146f,
        173.3f, 147.2f, 178.7f, 147f, 184f, 147f, 189.3f, 147f, 195f, 146.3f,
        200f, 146f, 205f, 145.7f, 211.7f, 145.2f, 214f, 145f, 211.7f, 146.5f,
        205f, 151.3f, 200f, 154f, 195f, 156.7f, 189.3f, 159.3f, 184f, 161f,
        178.7f, 162.7f, 173.3f, 163.5f, 168f, 164f, 162.7f, 164.5f, 157.3f, 164.8f,
        152f, 164f, 146.7f, 163.2f, 141.3f, 161.5f, 136f, 159f, 130.7f, 156.5f,
        125.3f, 152.2f, 120f, 149f, 114.7f, 145.8f, 109.3f, 142.7f, 104f, 140f,
        98.7f, 137.3f, 93.3f, 134.5f, 88f, 133f, 82.7f, 131.5f, 77.3f, 131.7f,
        72f, 131f, 66.7f, 130.3f, 60.3f, 130.2f, 56f, 129f, 51.7f, 127.8f,
        47.7f, 124.8f, 46f, 124f,
    ),
    1f to floatArrayOf(
        46f, 86f, 47.7f, 85.2f, 51.7f, 83.2f, 56f, 81f, 60.3f, 78.8f,
        66.7f, 75f, 72f, 73f, 77.3f, 71f, 82.7f, 69.8f, 88f, 69f,
        93.3f, 68.2f, 98.7f, 67.7f, 104f, 68f, 109.3f, 68.3f, 114.7f, 69.3f,
        120f, 71f, 125.3f, 72.7f, 130.7f, 75f, 136f, 78f, 141.3f, 81f,
        146.7f, 85.2f, 152f, 89f, 157.3f, 92.8f, 162.7f, 97.7f, 168f, 101f,
        173.3f, 104.3f, 178.7f, 106.5f, 184f, 109f, 189.3f, 111.5f, 194.7f, 114f,
        200f, 116f, 205.3f, 118f, 211.3f, 119.7f, 216f, 121f, 220.7f, 122.3f,
        226f, 123.5f, 228f, 124f, 226f, 124.5f, 220.7f, 126f, 216f, 127f,
        211.3f, 128f, 205.3f, 129.5f, 200f, 130f, 194.7f, 130.5f, 189.3f, 130.7f,
        184f, 130f, 178.7f, 129.3f, 173.3f, 127.8f, 168f, 126f, 162.7f, 124.2f,
        157.3f, 122.2f, 152f, 119f, 146.7f, 115.8f, 141.3f, 110.7f, 136f, 107f,
        130.7f, 103.3f, 125.3f, 99.5f, 120f, 97f, 114.7f, 94.5f, 109.3f, 93.3f,
        104f, 92f, 98.7f, 90.7f, 93.3f, 89.7f, 88f, 89f, 82.7f, 88.3f,
        77.3f, 88.2f, 72f, 88f, 66.7f, 87.8f, 60.3f, 88.3f, 56f, 88f,
        51.7f, 87.7f, 47.7f, 86.3f, 46f, 86f,
    ),
)
