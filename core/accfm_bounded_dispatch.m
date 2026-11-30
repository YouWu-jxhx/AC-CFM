function dispatch = accfm_bounded_dispatch(scheduled, minimum, maximum, target)
% Correct a signed imbalance once using the remaining headroom in that direction.
    dispatch = min(max(scheduled,minimum),maximum);
    remainder = target - sum(dispatch);
    if remainder >= 0
        room = maximum - dispatch;
    else
        room = dispatch - minimum;
    end
    totalRoom = sum(room);
    if totalRoom > 0
        dispatch = dispatch + sign(remainder)*min(1,abs(remainder)/totalRoom)*room;
    end
end
