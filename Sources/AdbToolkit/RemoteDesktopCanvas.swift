import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore
import RDPKit
import SwiftUI
import UIKit

// MARK: - 远程桌面画布
//
// 两种协议共用同一套视口缩放/平移、坐标映射和触控手势：
// - VNC：CALayer.contents 显示 RoyalVNCKit 帧缓冲快照；
// - RDP：AVSampleBufferDisplayLayer 显示 RDPKit 解码出的 CVImageBuffer。

@MainActor
final class RemoteCanvasSink {
    weak var view: RemoteCanvasView?

    func attach(_ view: RemoteCanvasView) {
        self.view = view
    }

    func showImage(_ image: CGImage, remoteSize: CGSize) {
        view?.showImage(image, remoteSize: remoteSize)
    }

    func presentVideo(_ presentation: RDPDecodedFramePresentation) {
        view?.presentVideo(presentation)
    }

    func clear() {
        view?.clearContent()
    }

    func resetViewport() {
        view?.resetViewport()
    }
}

struct RemoteCanvasRepresentable: UIViewRepresentable {
    let sink: RemoteCanvasSink
    let isRightClick: Bool
    let onPointerMove: (UInt16, UInt16) -> Void
    let onPointerButton: (RemotePointerButtonKind, Bool, UInt16, UInt16) -> Void

    func makeUIView(context: Context) -> RemoteCanvasView {
        let view = RemoteCanvasView()
        configure(view)
        sink.attach(view)
        return view
    }

    func updateUIView(_ uiView: RemoteCanvasView, context: Context) {
        configure(uiView)
        sink.attach(uiView)
    }

    private func configure(_ view: RemoteCanvasView) {
        view.onPointerMove = onPointerMove
        view.onPointerButton = onPointerButton
        view.tapButton = isRightClick ? .right : .left
    }
}

@MainActor
final class RemoteCanvasView: UIView {
    var onPointerMove: ((UInt16, UInt16) -> Void)?
    var onPointerButton: ((RemotePointerButtonKind, Bool, UInt16, UInt16) -> Void)?
    var tapButton: RemotePointerButtonKind = .left

    private let imageLayer = CALayer()
    private let videoLayer = AVSampleBufferDisplayLayer()
    private let sampleBufferFactory = RDPFrameSampleBufferFactory()

    private var remoteSize = CGSize.zero
    private var zoomScale: CGFloat = 1
    private var panOffset = CGPoint.zero
    private var panStartOffset = CGPoint.zero
    private var pinchStartZoom: CGFloat = 1
    private var activeDragButton: RemotePointerButtonKind?
    private var videoVisible = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .black
        isOpaque = true
        isMultipleTouchEnabled = true
        clipsToBounds = true

        imageLayer.contentsGravity = .resize
        imageLayer.isHidden = true
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = UIColor.black.cgColor
        videoLayer.isHidden = true
        layer.addSublayer(imageLayer)
        layer.addSublayer(videoLayer)

        installGestures()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutContent()
    }

    // MARK: 渲染

    func showImage(_ image: CGImage, remoteSize size: CGSize) {
        updateRemoteSize(size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        imageLayer.isHidden = false
        videoLayer.isHidden = true
        CATransaction.commit()
        videoVisible = false
        layoutContent()
    }

    func presentVideo(_ presentation: RDPDecodedFramePresentation) {
        let size = CGSize(width: CGFloat(presentation.frame.width),
                          height: CGFloat(presentation.frame.height))
        if size.width > 0, size.height > 0 {
            updateRemoteSize(size)
        }

        let needsFlush = sampleBufferFactory.willChangeDisplayFormat(for: presentation)
            || videoLayer.status == .failed
            || videoLayer.requiresFlushToResumeDecoding
        if needsFlush {
            videoLayer.flush()
        }
        do {
            let sampleBuffer = try sampleBufferFactory.makeSampleBuffer(for: presentation)
            videoLayer.enqueue(sampleBuffer)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.isHidden = true
            videoLayer.isHidden = false
            CATransaction.commit()
            videoVisible = true
        } catch {
            videoLayer.flush()
        }
    }

    func clearContent() {
        sampleBufferFactory.reset()
        if videoVisible || videoLayer.status == .failed || videoLayer.requiresFlushToResumeDecoding {
            videoLayer.flushAndRemoveImage()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        imageLayer.isHidden = true
        videoLayer.isHidden = true
        imageLayer.frame = .zero
        videoLayer.frame = .zero
        CATransaction.commit()
        videoVisible = false
        remoteSize = .zero
        zoomScale = 1
        panOffset = .zero
        activeDragButton = nil
    }

    func resetViewport() {
        zoomScale = 1
        panOffset = .zero
        layoutContent()
    }

    private func updateRemoteSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != remoteSize else { return }
        remoteSize = size
        if zoomScale <= 1 {
            zoomScale = 1
            panOffset = .zero
        }
        clampPanOffset()
        layoutContent()
    }

    private func layoutContent() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = contentRect
        imageLayer.frame = rect
        videoLayer.frame = rect
        CATransaction.commit()
    }

    private var contentRect: CGRect {
        guard remoteSize.width > 0, remoteSize.height > 0,
              bounds.width > 0, bounds.height > 0 else { return .zero }
        let fit = min(bounds.width / remoteSize.width, bounds.height / remoteSize.height)
        let size = CGSize(width: remoteSize.width * fit * zoomScale,
                          height: remoteSize.height * fit * zoomScale)
        let maxPanX = max(0, (size.width - bounds.width) / 2)
        let maxPanY = max(0, (size.height - bounds.height) / 2)
        let x = min(max(panOffset.x, -maxPanX), maxPanX)
        let y = min(max(panOffset.y, -maxPanY), maxPanY)
        return CGRect(x: bounds.midX - size.width / 2 + x,
                      y: bounds.midY - size.height / 2 + y,
                      width: size.width,
                      height: size.height)
    }

    private func clampPanOffset() {
        guard remoteSize.width > 0, remoteSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            panOffset = .zero
            return
        }
        let fit = min(bounds.width / remoteSize.width, bounds.height / remoteSize.height)
        let size = CGSize(width: remoteSize.width * fit * zoomScale,
                          height: remoteSize.height * fit * zoomScale)
        let maxPanX = max(0, (size.width - bounds.width) / 2)
        let maxPanY = max(0, (size.height - bounds.height) / 2)
        panOffset.x = min(max(panOffset.x, -maxPanX), maxPanX)
        panOffset.y = min(max(panOffset.y, -maxPanY), maxPanY)
    }

    // MARK: 坐标映射

    private func remotePoint(at point: CGPoint) -> RDPRemotePoint? {
        guard remoteSize.width > 0, remoteSize.height > 0 else { return nil }
        let viewport = RDPRemoteDisplayViewport(remotePixelSize: remoteSize,
                                                bounds: bounds,
                                                coordinateOrigin: .topLeft)
        return viewport.remotePoint(from: point, contentRect: contentRect)
    }

    private func nearestRemotePoint(at point: CGPoint) -> RDPRemotePoint? {
        guard remoteSize.width > 0, remoteSize.height > 0 else { return nil }
        let viewport = RDPRemoteDisplayViewport(remotePixelSize: remoteSize,
                                                bounds: bounds,
                                                coordinateOrigin: .topLeft)
        return viewport.nearestRemotePoint(from: point, contentRect: contentRect)
    }

    // MARK: 手势

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        addGestureRecognizer(longPress)

        let drag = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        drag.minimumNumberOfTouches = 1
        drag.maximumNumberOfTouches = 1
        addGestureRecognizer(drag)

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        addGestureRecognizer(twoFingerPan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let point = gesture.location(in: self)
        guard let remote = remotePoint(at: point) else { return }
        let button = tapButton
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onPointerMove?(remote.x, remote.y)
        onPointerButton?(button, true, remote.x, remote.y)
        onPointerButton?(button, false, remote.x, remote.y)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let point = gesture.location(in: self)
        guard let remote = remotePoint(at: point) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onPointerMove?(remote.x, remote.y)
        onPointerButton?(.right, true, remote.x, remote.y)
        onPointerButton?(.right, false, remote.x, remote.y)
    }

    @objc private func handleDrag(_ gesture: UIPanGestureRecognizer) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            guard let remote = remotePoint(at: point) else {
                activeDragButton = nil
                return
            }
            activeDragButton = .left
            onPointerMove?(remote.x, remote.y)
            onPointerButton?(.left, true, remote.x, remote.y)
        case .changed:
            guard activeDragButton != nil, let remote = nearestRemotePoint(at: point) else { return }
            onPointerMove?(remote.x, remote.y)
        case .ended, .cancelled, .failed:
            guard let button = activeDragButton else { return }
            activeDragButton = nil
            if let remote = nearestRemotePoint(at: point) {
                onPointerButton?(button, false, remote.x, remote.y)
            }
        default:
            break
        }
    }

    @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            panStartOffset = panOffset
        case .changed:
            let translation = gesture.translation(in: self)
            panOffset = CGPoint(x: panStartOffset.x + translation.x,
                                y: panStartOffset.y + translation.y)
            clampPanOffset()
            layoutContent()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartZoom = zoomScale
        case .changed:
            let next = min(4, max(1, pinchStartZoom * gesture.scale))
            zoomScale = next
            if next <= 1.001 {
                zoomScale = 1
                panOffset = .zero
            }
            clampPanOffset()
            layoutContent()
        default:
            break
        }
    }
}
