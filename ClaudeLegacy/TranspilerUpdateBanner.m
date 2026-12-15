//
//  TranspilerUpdateBanner.m
//  ClaudeLegacy
//

#import "TranspilerUpdateBanner.h"

static const NSTimeInterval kFinishedVisibleFor = 1.6;

@interface TranspilerUpdateBanner ()
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, assign) BOOL dismissing;
@end

@implementation TranspilerUpdateBanner

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.userInteractionEnabled = NO;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.18;
        self.layer.shadowRadius = 12;
        self.layer.shadowOffset = CGSizeMake(0, 4);

        UIVisualEffectView *card = [[UIVisualEffectView alloc]
            initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.layer.cornerRadius = 14;
        card.clipsToBounds = YES;
        [self addSubview:card];

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.labelColor;

        _detailLabel = [[UILabel alloc] init];
        _detailLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
        _detailLabel.textColor = UIColor.secondaryLabelColor;
        _detailLabel.textAlignment = NSTextAlignmentRight;
        [_detailLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _detailLabel]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.spacing = 8;
        row.translatesAutoresizingMaskIntoConstraints = NO;

        _progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
        _progressView.translatesAutoresizingMaskIntoConstraints = NO;
        _progressView.progressTintColor = [UIColor colorWithRed:0xD9/255.0 green:0x77/255.0 blue:0x57/255.0 alpha:1.0];
        _progressView.trackTintColor = UIColor.tertiarySystemFillColor;
        _progressView.layer.cornerRadius = 1.5;
        _progressView.clipsToBounds = YES;

        [card.contentView addSubview:row];
        [card.contentView addSubview:_progressView];
        [NSLayoutConstraint activateConstraints:@[
            [card.topAnchor constraintEqualToAnchor:self.topAnchor],
            [card.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [card.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [card.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [row.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:12],
            [row.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:16],
            [row.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-16],
            [_progressView.topAnchor constraintEqualToAnchor:row.bottomAnchor constant:10],
            [_progressView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [_progressView.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [_progressView.heightAnchor constraintEqualToConstant:3],
            [_progressView.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-13],
        ]];
    }
    return self;
}

- (void)showInView:(UIView *)view {
    [view addSubview:self];
    UILayoutGuide *safe = view.safeAreaLayoutGuide;
    NSLayoutConstraint *fill = [self.widthAnchor constraintEqualToAnchor:safe.widthAnchor constant:-32];
    fill.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [self.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [self.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.widthAnchor constraintLessThanOrEqualToConstant:440],
        fill,
    ]];
    [view layoutIfNeeded];

    self.alpha = 0;
    self.transform = CGAffineTransformMakeTranslation(0, -16);
    [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 1;
        self.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)setTitle:(NSString *)title detail:(NSString *)detail {
    self.titleLabel.text = title;
    self.detailLabel.text = detail;
    self.detailLabel.hidden = detail.length == 0;
}

- (float)progress {
    return self.progressView.progress;
}

- (void)setProgress:(float)progress animated:(BOOL)animated {
    // Never backwards: the reload resets module counts.
    progress = MAX(self.progressView.progress, MIN(1.0f, progress));
    [self.progressView setProgress:progress animated:animated];
}

- (void)finishWithTitle:(NSString *)title detail:(NSString *)detail {
    [self setTitle:title detail:detail];
    [self setProgress:1.0f animated:YES];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFinishedVisibleFor * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf dismiss];
    });
}

- (void)dismiss {
    if (self.dismissing || self.superview == nil) {
        return;
    }
    self.dismissing = YES;
    [UIView animateWithDuration:0.25 animations:^{
        self.alpha = 0;
        self.transform = CGAffineTransformMakeTranslation(0, -16);
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
    }];
}

@end
