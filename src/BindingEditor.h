#import "Bindings.h"

@interface LVBindingEditor : NSObject
- (instancetype)initWithBindings:(LVBindings *)bindings;
- (void)presentForWindow:(NSWindow *)window completion:(void (^)(LVBindings *bindings))completion;
@end
