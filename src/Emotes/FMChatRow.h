#import <UIKit/UIKit.h>

typedef NSDictionary *(*FMVODImages)(id message);
void FMObserveChatRow(CALayer *row, UIView *view, FMVODImages images);
