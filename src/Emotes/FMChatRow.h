#import <UIKit/UIKit.h>

typedef NSMapTable *(*FMVODImages)(id message);
void FMObserveChatRow(CALayer *row, UIView *view, FMVODImages images);
