//
//  TranspilerUpdateBanner.h
//  ClaudeLegacy
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// A small card at the top of the screen with a progress bar, shown while a
/// newer transpiler is downloaded and the page reloads with it. It never takes
/// touches: the page behind stays usable.
@interface TranspilerUpdateBanner : UIView

- (void)showInView:(UIView *)view;
- (void)setTitle:(NSString *)title detail:(nullable NSString *)detail;
- (void)setProgress:(float)progress animated:(BOOL)animated;
@property (nonatomic, readonly) float progress;
/// Fills the bar, shows the final text for a moment, then goes away.
- (void)finishWithTitle:(NSString *)title detail:(nullable NSString *)detail;
- (void)dismiss;

@end

NS_ASSUME_NONNULL_END
