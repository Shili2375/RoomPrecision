import ARKit
import CoreImage
import MetalKit
import RoomCore
import SwiftUI

/// Presents video directly from the AR session that supplies survey frames.
struct CameraFramePreview: UIViewRepresentable {
    var frame: () -> ARFrame?
    var onAttach: () -> Void
    var onFirstPicture: () -> Void = {}
    var onPick: ((CGPoint) -> Void)?
    var prefersSoftware = false

    func makeUIView(context: Context) -> CameraFrameSurface {
        let surface = CameraFrameSurface(frame: .zero, prefersSoftware: prefersSoftware)
        updateUIView(surface, context: context)
        return surface
    }

    func updateUIView(_ view: CameraFrameSurface, context: Context) {
        view.frameSource = frame
        view.onAttach = onAttach
        view.onFirstPicture = onFirstPicture
        view.onPick = onPick
    }
}

final class CameraFrameSurface: UIView, MTKViewDelegate {
    var frameSource: () -> ARFrame? = { nil }
    var onAttach: () -> Void = {}
    var onFirstPicture: () -> Void = {}
    var onPick: ((CGPoint) -> Void)?

    private let imageView = UIImageView()
    private var metal: MTKView?
    private let metalContext: CIContext?
    private lazy var softwareContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    private let softwareQueue = DispatchQueue(label: "roomprecision.camera.preview.cpu", qos: .userInitiated)
    private let commandQueue: MTLCommandQueue?
    private let inFlight = DispatchSemaphore(value: 2)
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var softwareTimer: Timer?
    private var softwareDrawing = false
    private var firstFrameShown = false
    private var missingDrawable = 0
    private var shownTimestamp = -Double.infinity
    private var imageToView = CGAffineTransform.identity

    init(frame: CGRect, prefersSoftware: Bool) {
        let device = prefersSoftware ? nil : MTLCreateSystemDefaultDevice()
        commandQueue = device?.makeCommandQueue()
        metalContext = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
        if let device, commandQueue != nil {
            let view = MTKView(frame: .zero, device: device)
            view.delegate = self
            view.framebufferOnly = false
            view.colorPixelFormat = .bgra8Unorm
            view.preferredFramesPerSecond = 30
            view.isPaused = true
            view.isUserInteractionEnabled = false
            addSubview(view)
            metal = view
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        addGestureRecognizer(tap)
        accessibilityLabel = "相机预览"
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        metal?.frame = bounds
        imageView.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            metal?.isPaused = true
            softwareTimer?.invalidate()
            softwareTimer = nil
            return
        }
        if let metal, !metal.isHidden {
            metal.isPaused = false
        } else {
            startSoftwarePreview()
        }
        // UIKit has attached the preview and SwiftUI can safely update state.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.onAttach()
        }
    }

    private func preparedFrame(width: CGFloat, height: CGFloat) -> (CIImage, TimeInterval, CGAffineTransform)? {
        guard let window, bounds.width > 0, bounds.height > 0,
              let frame = frameSource(), frame.timestamp > shownTimestamp else { return nil }
        let orientation = window.windowScene?.interfaceOrientation ?? .portrait
        let transform = frame.displayTransform(for: orientation, viewportSize: bounds.size)
        let image = CIImage(cvPixelBuffer: frame.capturedImage)
        let mapping = CameraDisplayMapping(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                           tx: transform.tx, ty: transform.ty)
        guard let pixels = mapping.pixelTransform(imageWidth: image.extent.width, imageHeight: image.extent.height,
                                                   displayWidth: width, displayHeight: height) else { return nil }
        let projected = image.transformed(by: CGAffineTransform(a: pixels.a, b: pixels.b, c: pixels.c, d: pixels.d,
                                                                 tx: pixels.tx, ty: pixels.ty))
        return (projected, frame.timestamp, transform)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { shownTimestamp = -.infinity }

    func draw(in view: MTKView) {
        guard window != nil, view.drawableSize.width > 0, view.drawableSize.height > 0,
              let (image, timestamp, transform) = preparedFrame(width: view.drawableSize.width, height: view.drawableSize.height),
              inFlight.wait(timeout: .now()) == .success else { return }
        guard let drawable = view.currentDrawable, let commands = commandQueue?.makeCommandBuffer(), let metalContext else {
            inFlight.signal()
            missingDrawable += 1
            if missingDrawable >= 8 { startSoftwarePreview() }
            return
        }
        missingDrawable = 0
        let size = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
        metalContext.render(image, to: drawable.texture, commandBuffer: commands, bounds: size, colorSpace: colorSpace)
        commands.present(drawable)
        let permits = inFlight
        let reportsFirst = !firstFrameShown
        commands.addCompletedHandler { [weak self] result in
            permits.signal()
            if result.status == .error {
                DispatchQueue.main.async { self?.startSoftwarePreview() }
            } else if reportsFirst {
                DispatchQueue.main.async { self?.pictureShown() }
            }
        }
        shownTimestamp = timestamp
        imageToView = transform
        commands.commit()
    }

    private func startSoftwarePreview() {
        guard window != nil, softwareTimer == nil else { return }
        metal?.isPaused = true
        metal?.isHidden = true
        shownTimestamp = -.infinity
        let timer = Timer(timeInterval: 0.1, target: self, selector: #selector(drawSoftware(_:)), userInfo: nil, repeats: true)
        softwareTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func drawSoftware(_ timer: Timer) {
        guard !softwareDrawing, window != nil, bounds.width > 0, bounds.height > 0 else { return }
        let factor = min(1, 640/max(bounds.width, bounds.height))
        let w = max(1, (bounds.width*factor).rounded()), h = max(1, (bounds.height*factor).rounded())
        guard let (image, timestamp, transform) = preparedFrame(width: w, height: h) else { return }
        softwareDrawing = true
        let context = softwareContext
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        softwareQueue.async { [weak self] in
            let rendered = context.createCGImage(image, from: rect)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.softwareDrawing = false
                guard self.window != nil, self.softwareTimer != nil, let rendered else { return }
                self.imageView.image = UIImage(cgImage: rendered)
                self.imageToView = transform
                self.shownTimestamp = timestamp
                self.pictureShown()
            }
        }
    }

    private func pictureShown() {
        guard !firstFrameShown, window != nil else { return }
        firstFrameShown = true
        onFirstPicture()
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard firstFrameShown, bounds.width > 0, bounds.height > 0 else { return }
        let point = tap.location(in: self)
        onPick?(CGPoint(x: point.x/bounds.width, y: point.y/bounds.height).applying(imageToView.inverted()))
    }
}
