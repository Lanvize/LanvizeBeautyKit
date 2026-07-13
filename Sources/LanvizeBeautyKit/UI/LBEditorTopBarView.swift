import UIKit
import SwiftUI

final class LBEditorTopBarView: UIView {

  enum TopBarItem: String {
    case back = "返回"
    case album = "相册"
    case rotate = "旋转"
    case flip = "翻转"

    var iconName: String {
      switch self {
      case .back:
        return "chevron.left"
      case .album:
        return "photo.on.rectangle"
      case .rotate:
        return "rotate.right"
      case .flip:
        return "arrow.left.and.right.righttriangle.left.righttriangle.right"
      }
    }
  }

  var onItemTap: ((TopBarItem) -> Void)?

  private let actionRowStackView = UIStackView()
  private let dividerView = UIView()

  private var currentSourceType: LBSourceType = .photo
  var safeAreaTopPadding: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    setupViews()
    setupLayout()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func setupViews() {
    backgroundColor = UIColor(LBEditorLayout.topBarBackgroundColor)

    actionRowStackView.axis = .horizontal
    actionRowStackView.distribution = .fillEqually
    actionRowStackView.spacing = 0

    dividerView.backgroundColor = UIColor(LBEditorLayout.topBarDividerColor)

    addSubview(actionRowStackView)
    addSubview(dividerView)
  }

  private func setupLayout() {
    actionRowStackView.translatesAutoresizingMaskIntoConstraints = false
    dividerView.translatesAutoresizingMaskIntoConstraints = false

    NSLayoutConstraint.activate([
      actionRowStackView.topAnchor.constraint(equalTo: topAnchor, constant: LBEditorLayout.topBarStatusAreaHeight),
      actionRowStackView.leadingAnchor.constraint(equalTo: leadingAnchor),
      actionRowStackView.trailingAnchor.constraint(equalTo: trailingAnchor),
      actionRowStackView.heightAnchor.constraint(equalToConstant: LBEditorLayout.topBarActionRowHeight),

      dividerView.topAnchor.constraint(equalTo: actionRowStackView.bottomAnchor),
      dividerView.leadingAnchor.constraint(equalTo: leadingAnchor),
      dividerView.trailingAnchor.constraint(equalTo: trailingAnchor),
      dividerView.heightAnchor.constraint(equalToConstant: LBEditorLayout.topBarDividerHeight),
      dividerView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  func configure(sourceType: LBSourceType) {
//    guard currentSourceType != sourceType else { return }
    currentSourceType = sourceType
    rebuildButtons()
  }

  private func rebuildButtons() {
    actionRowStackView.arrangedSubviews.forEach { $0.removeFromSuperview() }

    let items = buttonsForSourceType(currentSourceType)
    for item in items {
      let button = createButton(for: item)
      actionRowStackView.addArrangedSubview(button)
    }
  }

  private func buttonsForSourceType(_ sourceType: LBSourceType) -> [TopBarItem] {
    switch sourceType {
    case .camera:
      return [.back, .flip]
    case .photo, .video:
      return [.back, .album, .rotate, .flip]
    }
  }

  private func createButton(for item: TopBarItem) -> UIButton {
    let button = UIButton(type: .system)
    button.tag = itemTag(for: item)

    let stackView = UIStackView()
    stackView.axis = .horizontal
    stackView.alignment = .center
    stackView.spacing = LBEditorLayout.topBarCellIconTextSpacing
    stackView.isUserInteractionEnabled = false

    let iconImageView = UIImageView()
    iconImageView.image = UIImage(systemName: item.iconName)
    iconImageView.tintColor = UIColor(LBEditorLayout.topBarTextColor)
    iconImageView.contentMode = .scaleAspectFit
    iconImageView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      iconImageView.widthAnchor.constraint(equalToConstant: LBEditorLayout.topBarIconSize),
      iconImageView.heightAnchor.constraint(equalToConstant: LBEditorLayout.topBarIconSize),
    ])

    let titleLabel = UILabel()
    titleLabel.text = item.rawValue
    titleLabel.font = UIFont.systemFont(ofSize: LBEditorLayout.topBarFontSize)
    titleLabel.textColor = UIColor(LBEditorLayout.topBarTextColor)
    titleLabel.textAlignment = .center

    stackView.addArrangedSubview(iconImageView)
    stackView.addArrangedSubview(titleLabel)

    button.addSubview(stackView)
    stackView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stackView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
      stackView.centerYAnchor.constraint(equalTo: button.centerYAnchor),
    ])

    button.addTarget(self, action: #selector(buttonTapped(_:)), for: .touchUpInside)
    
    return button
  }

  private func itemTag(for item: TopBarItem) -> Int {
    switch item {
    case .back: return 0
    case .album: return 1
    case .rotate: return 2
    case .flip: return 3
    }
  }

  private func item(for tag: Int) -> TopBarItem? {
    switch tag {
    case 0: return .back
    case 1: return .album
    case 2: return .rotate
    case 3: return .flip
    default: return nil
    }
  }

  @objc private func buttonTapped(_ sender: UIButton) {
    guard let item = item(for: sender.tag) else { return }
    onItemTap?(item)
  }
}
