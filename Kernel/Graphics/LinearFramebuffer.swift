struct LinearFramebuffer {
    let baseAddress: UInt
    let width: Int
    let height: Int
    let strideInPixels: Int
    let pixelFormat: PixelFormat

    init(
        baseAddress: UInt,
        width: Int,
        height: Int,
        strideInPixels: Int,
        pixelFormat: PixelFormat = .xrgb8888
    ) {
        self.baseAddress = baseAddress
        self.width = width
        self.height = height
        self.strideInPixels = strideInPixels
        self.pixelFormat = pixelFormat
    }

    func fill(_ color: PixelColor) {
        fill(
            Rectangle(x: 0, y: 0, width: width, height: height),
            color: color
        )
    }

    func fill(_ rectangle: Rectangle, color: PixelColor) {
        guard rectangle.width > 0,
              rectangle.height > 0,
              width > 0,
              height > 0,
              strideInPixels >= width,
              strideInPixels > 0,
              height <= Int.max / strideInPixels
        else {
            return
        }

        var startX = rectangle.x
        var startY = rectangle.y
        var endX = saturatedEnd(rectangle.x, rectangle.width)
        var endY = saturatedEnd(rectangle.y, rectangle.height)

        if startX < 0 { startX = 0 }
        if startY < 0 { startY = 0 }
        if endX > width { endX = width }
        if endY > height { endY = height }
        guard startX < endX,
              startY < endY,
              let pixels = UnsafeMutableRawPointer(bitPattern: baseAddress)?
                .assumingMemoryBound(to: UInt32.self)
        else {
            return
        }

        let storedColor: UInt32
        switch pixelFormat {
        case .b8g8r8x8:
            storedColor = color.xrgb & 0x00ff_ffff
        case .b8g8r8a8:
            storedColor = color.xrgb | 0xff00_0000
        }
        var y = startY
        while y < endY {
            var x = startX
            let row = pixels.advanced(by: y * strideInPixels)
            while x < endX {
                row.advanced(by: x).pointee = storedColor
                x += 1
            }
            y += 1
        }
    }

    func stroke(_ rectangle: Rectangle, color: PixelColor, thickness: Int = 1) {
        guard rectangle.width > 0,
              rectangle.height > 0,
              thickness > 0
        else {
            return
        }
        let maximumThickness = rectangle.width < rectangle.height
            ? rectangle.width
            : rectangle.height
        let boundedThickness = thickness < maximumThickness
            ? thickness
            : maximumThickness
        let endX = saturatedEnd(rectangle.x, rectangle.width)
        let endY = saturatedEnd(rectangle.y, rectangle.height)
        fill(
            Rectangle(
                x: rectangle.x,
                y: rectangle.y,
                width: rectangle.width,
                height: boundedThickness
            ),
            color: color
        )
        fill(
            Rectangle(
                x: rectangle.x,
                y: endY - boundedThickness,
                width: rectangle.width,
                height: boundedThickness
            ),
            color: color
        )
        fill(
            Rectangle(
                x: rectangle.x,
                y: rectangle.y,
                width: boundedThickness,
                height: rectangle.height
            ),
            color: color
        )
        fill(
            Rectangle(
                x: endX - boundedThickness,
                y: rectangle.y,
                width: boundedThickness,
                height: rectangle.height
            ),
            color: color
        )
    }

    func drawText(
        _ text: StaticString,
        at origin: Point,
        color: PixelColor,
        scale: Int = 1
    ) {
        guard scale > 0 else { return }
        text.withUTF8Buffer { bytes in
            var x = origin.x
            var y = origin.y
            for byte in bytes {
                if byte == 10 {
                    x = origin.x
                    y = advancedCoordinate(y, by: scale, count: 9)
                } else {
                    drawCharacter(byte, at: Point(x: x, y: y), color: color, scale: scale)
                    x = advancedCoordinate(x, by: scale, count: 6)
                }
            }
        }
    }

    func drawCharacter(
        _ character: UInt8,
        at origin: Point,
        color: PixelColor,
        scale: Int
    ) {
        guard scale > 0 else { return }
        let glyph = BitmapFont.glyph(for: character)
        var row = 0
        var y = origin.y
        while row < 7 {
            let bits = UInt8(truncatingIfNeeded: glyph >> UInt64(row * 5))
            var column = 0
            var x = origin.x
            while column < 5 {
                if bits & (1 << UInt8(4 - column)) != 0 {
                    fill(
                        Rectangle(
                            x: x,
                            y: y,
                            width: scale,
                            height: scale
                        ),
                        color: color
                    )
                }
                column += 1
                if column < 5 {
                    let nextX = x.addingReportingOverflow(scale)
                    guard !nextX.overflow else { break }
                    x = nextX.partialValue
                }
            }
            row += 1
            if row < 7 {
                let nextY = y.addingReportingOverflow(scale)
                guard !nextY.overflow else { break }
                y = nextY.partialValue
            }
        }
    }

    private func saturatedEnd(_ origin: Int, _ length: Int) -> Int {
        let end = origin.addingReportingOverflow(length)
        return end.overflow ? Int.max : end.partialValue
    }

    private func advancedCoordinate(
        _ coordinate: Int,
        by positiveStep: Int,
        count: Int
    ) -> Int {
        var result = coordinate
        var index = 0
        while index < count {
            let advanced = result.addingReportingOverflow(positiveStep)
            guard !advanced.overflow else { return Int.max }
            result = advanced.partialValue
            index += 1
        }
        return result
    }
}
