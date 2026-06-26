package com.kafka_choreography_saga.order_service.service;

import com.kafka_choreography_saga.order_service.dto.OrderRequest;
import com.kafka_choreography_saga.order_service.entity.Order;
import com.kafka_choreography_saga.order_service.repository.OrderRepository;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

@Service
@RequiredArgsConstructor
@Slf4j
public class OrderService {

    private final OrderRepository orderRepository;
    private final KafkaProducerService kafkaProducerService;

    @Transactional
    public Order createOrder(OrderRequest orderRequest) {
        Order order = Order.builder()
                .customerId(orderRequest.getCustomerId())
                .totalAmount(orderRequest.getTotalAmount())
                .status("PENDING")
                .build();
        
        Order savedOrder = orderRepository.save(order);
        log.info("Order saved with ID: {}", savedOrder.getId());

        String eventPayload = String.format("{\"orderId\":%d, \"customerId\":%d, \"totalAmount\":%s}", 
            savedOrder.getId(), savedOrder.getCustomerId(), savedOrder.getTotalAmount().toString());

        kafkaProducerService.sendMessage(eventPayload);
        
        return savedOrder;
    }

    public Order getOrder(Long id) {
        return orderRepository.findById(id)
                .orElseThrow(() -> new RuntimeException("Order not found with id: " + id));
    }
}
